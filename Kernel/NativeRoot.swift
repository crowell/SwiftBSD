#if NATIVE_ROOT
// boot1.efi supplies the partition containing /boot/loader.efi. Access to
// firmware is synchronous and ends before the kernel takes over the MMU.
// Only the loader knows the EFI calling convention and DMA alignment rules.
public typealias ReadBlocks = @convention(c) (UInt64, UInt64, UInt64, UInt64) -> UInt64

// Private scratch during native_load only. UEFI has already reserved
// these pages. The running kernel reclaims this memory after handoff,
// and builds its own index from fresh reads using its frame allocator.
enum BootRecords {
    static let bytes = 128 << 20
    #if arch(x86_64)
    private static let base: UInt = 0x1800_0000
    #else
    private static let base: UInt = 0x4900_0000
    #endif

    static func read<T>(at offset: Int, count: Int, _ body: (Span<UInt8>) -> T) -> T? {
        guard offset >= 0, count > 0, count <= bytes - offset else { return nil }
        let start = unsafe UnsafePointer<UInt8>(bitPattern: base + UInt(offset))!
        let data = unsafe UnsafeBufferPointer(start: start, count: count)
        return unsafe body(data.span)
    }

    static func write(at offset: Int, bytes data: Span<UInt8>) -> Bool {
        guard offset >= 0, !data.isEmpty, data.count <= bytes - offset else { return false }
        let target = unsafe UnsafeMutablePointer<UInt8>(bitPattern: base + UInt(offset))!
        var span = unsafe UnsafeMutableBufferPointer(start: target, count: data.count).mutableSpan
        for i in 0..<data.count { span[i] = data[i] }
        return true
    }
}

private struct BootPartition: UFSBlockDevice {
    let sectors, context: UInt64
    let transfer: ReadBlocks

    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        guard sector < sectors, !bytes.isEmpty, bytes.count <= 131072,
              bytes.count % 512 == 0, UInt64(bytes.count / 512) <= sectors - sector else { return false }
        return bytes.withUnsafeMutableBufferPointer { buffer in
            let address = UInt64(UInt(bitPattern: buffer.baseAddress!))
            return transfer(context, sector, address, UInt64(buffer.count)) == 0
        }
    }
}

// Only the reserved compact world and rescue regions may be populated.
// Both are supervisor read-only once the kernel installs its page tables.
private func fillRegion(_ address: UInt64, _ count: Int, _ fill: (inout MutableSpan<UInt8>) -> Bool) -> Bool {
    let start = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(address))!
    let buffer = unsafe UnsafeMutableBufferPointer(start: start, count: count)
    var bytes = unsafe buffer.mutableSpan
    return fill(&bytes)
}

private func populate(alternate: Bool, _ load: (Span<UInt8>, inout MutableSpan<UInt8>) -> Bool) -> UInt64 {
    #if FULL_BASE
    #if arch(x86_64) && XFCE && PACKAGES
    let volume: UInt64 = 0x4800_0000
    #elseif arch(x86_64)
    let volume: UInt64 = 0x4000_0000
    #else
    let volume: UInt64 = 0x8000_0000
    #endif
    return Platform.withWorld { manifest in
        let size = BaseImage.nativeSize(manifest)
        guard size >= 24, size < 1 << 30 else { return 2 }
        var result: UInt64 = 2
        _ = fillRegion(volume, size) {
            #if XFCE && PACKAGES && NATIVE_DISK
            // The installed package tree can change size or disappear.
            // Select the immutable tree once. Never retry an individual
            // failed load against the mutable copy.
            result = BaseImage.populate(manifest, &$0) { path, bytes in
                let prefix = "/usr/local/".utf8Span.span
                guard alternate, path.count >= prefix.count,
                      path.extracting(0..<prefix.count).equals("/usr/local/") else {
                    return load(path, &bytes)
                }
                let root = "/boot/swiftbsd-local/".utf8Span.span
                let suffix = path.extracting(prefix.count...)
                var redirected = InlineArray<1024, UInt8>(repeating: 0)
                guard !suffix.isEmpty, suffix.count < redirected.count - root.count else { return false }
                for i in 0..<root.count { redirected[i] = root[i] }
                for i in 0..<suffix.count { redirected[root.count + i] = suffix[i] }
                return load(redirected.span.extracting(0..<(root.count + suffix.count)), &bytes)
            }
            if result == 0 { unsafe BootIdentity.separateLocal = alternate ? 1 : 0 }
            #else
            result = BaseImage.populate(manifest, &$0, load)
            #endif
            return result == 0
        }
        return result
    }
    #else
    guard guest_size() > 0, guest_size() < 32 << 20,
          fillRegion(guest_address(), Int(guest_size()), { load("/rescue/sh".utf8Span.span, &$0) })
    else { return 1 }
    var failure: UInt64 = 2
    _ = fillRegion(world_address(), Int(world_size())) {
        failure = World.loadNative(&$0, load)
        return failure == 0
    }
    return failure
    #endif
}

@_cdecl("swiftbsd_boot_files")
public func bootFiles(_ context: UInt64, _ sectors: UInt64, _ transfer: ReadBlocks) -> UInt64 {
    let disk = BootPartition(sectors: sectors, context: context, transfer: transfer)
    #if XFCE && PACKAGES && NATIVE_DISK
    let local = "/boot/swiftbsd-local".utf8Span.span
    #else
    let alternate = false
    #endif
    if let ufs = UFS2(disk) {
        #if XFCE && PACKAGES && NATIVE_DISK
        let directory = ufs.lookup(local, follow: false)
        if let directory, !directory.directory { return 2 }
        let alternate = directory != nil
        #endif
        var reader = UFS2.BootReader(ufs)
        let result = populate(alternate: alternate) { path, bytes in reader.readExact(path, into: &bytes) }
        #if NATIVE_DISK
        if result == 0 {
            unsafe BootIdentity.sectors = sectors
            unsafe BootIdentity.fsid = ufs.fsid
        }
        #endif
        return result == 0 ? 10 : result
    }
    #if NATIVE_ZFS
    if var pool = ZFS.open(sectors: sectors, read: { disk.read($0, into: &$1) }) {
        #if XFCE && PACKAGES && NATIVE_DISK
        let directory = pool.info(local, read: { disk.read($0, into: &$1) })
        if let directory, !directory.directory { return 2 }
        let alternate = directory != nil
        #endif
        let result = populate(alternate: alternate) { path, bytes in
            pool.readExact(path, into: &bytes, read: { disk.read($0, into: &$1) })
        }
        #if NATIVE_DISK
        if result == 0 {
            unsafe BootIdentity.sectors = sectors
            unsafe BootIdentity.zfs = pool.identity
        }
        #endif
        return result == 0 ? 11 : result
    }
    #endif
    return 3
}
#endif
