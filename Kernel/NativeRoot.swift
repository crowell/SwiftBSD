#if NATIVE_ROOT
// boot1.efi supplies the partition containing /boot/loader.efi. Access to
// firmware is synchronous and ends before the kernel takes over the MMU.
// Only the loader knows the EFI calling convention and DMA alignment rules.
public typealias ReadBlocks = @convention(c) (UInt64, UInt64, UInt64, UInt64) -> UInt64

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

private func populate(_ load: (Span<UInt8>, inout MutableSpan<UInt8>) -> Bool) -> UInt64 {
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
            result = BaseImage.populate(manifest, &$0, load)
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
    if let ufs = UFS2(disk) {
        let result = populate { path, bytes in
            guard let file = ufs.lookup(path), file.regular, file.size == UInt64(bytes.count) else { return false }
            let size = bytes.count
            return ufs.read(file, offset: 0, into: &bytes) == size
        }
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
        let result = populate { path, bytes in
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
