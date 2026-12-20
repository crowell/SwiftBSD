// FreeBSD 15.2 sys/mount.h, LP64 struct statfs on arm64 and amd64.
enum Mounts {
    private static let recordSize: UInt64 = 2344
    private static var fixed: UInt64 {
        #if STORAGE
        #if NATIVE_DISK && PACKAGES && XFCE
        if NativeDesktop.active { return 3 }
        #endif
        return Filesystem.dataMounted ? 4 : 3
        #else
        3
        #endif
    }

    // Count each immutable inode once, even when it has many hard links.
    // Only compute this on the first request for the root volume.
    private static let rootFiles: UInt64 = {
        if !BaseImage.active {
            // Compact world plus fourteen directories, motd and the shared rescue image.
            return UInt64(World.count) + 16
        }
        var total: UInt64 = 0
        for i in 0..<BaseImage.count where BaseImage.stat(i)?.inode == UInt64(i + 1024) {
            total += 1
        }
        return total
    }()

    private static func encode(_ id: UInt64, usage: (used: Int, capacity: Int, slotBytes: Int),
                               tmp: (size: UInt64, blocks: UInt64, free: UInt64),
                               into data: inout MutableSpan<UInt8>, at start: Int) {
        func word(_ i: Int, _ value: UInt64) { data.storeWord(value, at: start + i) }
        func text(_ i: Int, _ name: String) {
            let bytes = name.utf8Span.span
            for j in 0..<bytes.count { data[start + i + j] = bytes[j] }
        }
        // Type numbers are the low byte of FreeBSD's fnv_32_str(vfc_name).
        func volume(_ type: UInt64, _ kind: String, _ source: String, _ path: String,
                    flags: UInt64, block: UInt64, blocks: UInt64, free: UInt64,
                    files: UInt64, available: UInt64, writableBlocks: UInt64? = nil) {
            word(0, type << 32 | 0x20140518) // f_version and f_type
            word(8, flags)
            word(16, block)
            word(24, min(block, 4096))
            word(32, blocks)
            word(40, free)
            word(48, writableBlocks ?? free)
            word(56, files)
            word(64, available)
            word(184, 255) // f_namemax, f_owner = root
            word(192, type << 32 | id)
            text(280, kind)
            text(296, source)
            text(1320, path)
        }
        switch id {
        case 1:
            #if NATIVE_DISK
            if NativeFiles.active, let layout = VirtioBlock.attachRoot() {
                let flags: UInt64 = NativeFiles.writable ? 0x5008 : 0x5009
                if layout.zfs {
                    let usage = NativeFiles.zfsUsage
                    volume(Filesystem.rootType, "zfs", "zroot/ROOT/default", "/",
                           flags: flags, block: 512, blocks: usage?.blocks ?? layout.sectors,
                           free: usage?.free ?? 0, files: rootFiles, available: 0,
                           writableBlocks: usage?.available ?? 0)
                } else {
                    func ufs(_ path: String) {
                        let usage = NativeFiles.ufsUsage
                        volume(Filesystem.rootType, "ufs", path, "/",
                               flags: flags, block: usage?.block ?? 512, blocks: usage?.blocks ?? layout.sectors,
                               free: usage?.free ?? 0, files: usage?.files ?? rootFiles, available: usage?.available ?? 0)
                    }
                    switch VirtioBlock.transport {
                    case .virtio: ufs("/dev/vtbd0p2")
                    case .ahci: ufs("/dev/ada0p2")
                    case .nvme: ufs("/dev/nda0p2")
                    }
                }
                return
            }
            #endif
            let full = BaseImage.active
            let bytes = full ? Platform.withBase { $0.count } :
                Platform.withWorld { $0.count } + Platform.withRescue { $0.count }
            func root(_ source: String) {
                volume(Filesystem.rootType, "swiftbsd", source, "/",
                       flags: 0x5009, block: 4096, blocks: (UInt64(bytes) + 4095) / 4096,
                       free: 0, files: rootFiles, available: 0)
            }
            if full { root("base") } else { root("world") }
        case 2:
            // Match FreeBSD devfs_statfs for the device-only mount.
            volume(113, "devfs", "devfs", "/dev", flags: 0x100c,
                   block: 512, blocks: 2, free: 2, files: 0, available: 0)
        default:
            // File slots and data blocks can run out independently.
            let free = UInt64(usage.capacity - usage.used)
            #if STORAGE
            if id == 4 {
                #if PACKAGES
                let flags: UInt64 = Filesystem.quotasEnabled ? 0x3008 : 0x1008 // MNT_QUOTA
                #else
                let flags: UInt64 = 0x100c
                #endif
                #if PACKAGES && XFCE
                let blocks = DataVolume.blockCount
                let unused = UInt64(blocks - Filesystem.usedBlocks)
                #else
                let blocks = usage.capacity
                let unused = free
                #endif
                #if NATIVE_DISK
                let source = "/dev/vtbd0p3"
                #else
                let source = "/dev/vtbd0"
                #endif
                volume(143, "swiftbsd", source, "/data", flags: Filesystem.dataFailed ? flags | 1 : flags,
                       block: UInt64(usage.slotBytes), blocks: UInt64(blocks), free: unused,
                       files: UInt64(usage.capacity + 1), available: free)
                return
            }
            #endif
            if id >= 6 {
                #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                if Filesystem.describeFAT(id, { path, source, fat, readOnly in
                    volume(212, "msdosfs", "", "", flags: readOnly ? 0x100d : 0x100c,
                           block: UInt64(512 * fat.unit), blocks: UInt64(fat.clusters),
                           free: UInt64(fat.free), files: 0, available: 0)
                    word(184, 12)
                    for j in 0..<source.count { data[start + 296 + j] = source[j] }
                    for j in 0..<path.count { data[start + 1320 + j] = path[j] }
                }) { return }
                #endif
                _ = Filesystem.describeMount(id) { path, fdesc, readOnly in
                    let flags: UInt64 = readOnly ? 0x100d : 0x100c
                    if fdesc {
                        volume(89, "fdescfs", "fdescfs", "", flags: flags,
                               block: 512, blocks: 2, free: 2, files: 0, available: 0)
                    } else {
                        volume(135, "tmpfs", "tmpfs", "", flags: flags,
                               block: tmp.size, blocks: tmp.blocks, free: tmp.free,
                               files: UInt64(usage.capacity + 1), available: free)
                    }
                    for j in 0..<path.count { data[start + 1320 + j] = path[j] }
                }
                return
            }
            volume(135, "tmpfs", "tmpfs", "/tmp", flags: 0x0800100c,
                   block: tmp.size, blocks: tmp.blocks, free: tmp.free,
                   files: UInt64(usage.capacity + 1), available: free)
        }
    }

    static func call(_ r: UserFrame, fs: borrowing Filesystem, uid: UInt64 = 0) -> ResultCode? {
        let count = fixed + Filesystem.liveMounts
        let first, records, address: UInt64
        switch r.x8 {
        case 555, 556, 558: // statfs, fstatfs, fhstatfs
            let mount: ResultCode
            switch r.x8 {
            case 555: mount = fs.mountID(path: r.x0, uid: uid)
            case 556: mount = fs.mountID(descriptor: r.x0)
            default: mount = fs.mountID(handle: r.x0, uid: uid)
            }
            guard case .value(let id) = mount else { return mount }
            let visible = Filesystem.publicMount(id)
            guard visible > 0, visible <= fixed || visible >= 6 else { return .error(9) }
            first = visible
            records = 1
            address = r.x1
        case 557: // getfsstat
            let mode = r.x2 & 0xffff_ffff
            guard mode == 1 || mode == 2, r.x1 <= Int64.max else { return .error(22) }
            if r.x0 == 0 || r.x1 == 0 { return .value(count) }
            first = 1
            records = min(count, r.x1 / recordSize)
            if records == 0 { return .value(0) }
            address = r.x0
        default: return nil
        }
        // Directory walks call fstatfs for each open. Skip the mutable
        // inode scans unless the result includes that particular mount.
        let empty = (used: 0, capacity: 0, slotBytes: 0)
        let needTmp = first != 4 && first + records > 3
        let usage = needTmp ? fs.temporaryUsage : empty
        #if PACKAGES && XFCE
        let cache = needTmp ? Filesystem.temporaryBlocks : (used: 0, available: 0)
        let tmp = (UInt64(DataVolume.slotBytes), UInt64(cache.used + cache.available), UInt64(cache.available))
        #elseif NATIVE_DISK && !STORAGE
        let pages = needTmp ? Filesystem.temporaryPages : (used: 0, available: 0)
        let tmp = (UInt64(4096), UInt64(pages.used + pages.available), UInt64(pages.available))
        #else
        let tmp = (UInt64(usage.slotBytes), UInt64(usage.capacity), UInt64(usage.capacity - usage.used))
        #endif
        #if STORAGE
        let disk = first <= 4 && first + records > 4 && fixed >= 4 ? fs.dataUsage : empty
        #endif
        guard UserSpace.write(address, records * recordSize, { bytes in
            bytes.update(repeating: 0)
            for i in 0..<records {
                let ordinal = first + i
                let id = r.x8 == 557 && ordinal > fixed ? Filesystem.mountNumber(ordinal - fixed - 1) : ordinal
                #if STORAGE
                let current = id == 4 ? disk : usage
                #else
                let current = usage
                #endif
                encode(id, usage: current, tmp: tmp, into: &bytes, at: Int(i * recordSize))
            }
        }) else { return .error(14) }
        return .value(r.x8 == 557 ? records : 0)
    }
}
