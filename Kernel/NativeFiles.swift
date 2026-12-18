#if NATIVE_DISK
// The EFI stage runs before the kernel clears .bss. Nonzero initializers
// put the identity in .data. No firmware addresses survive this handoff.
enum BootIdentity {
    nonisolated(unsafe) static var sectors: UInt64 = .max
    nonisolated(unsafe) static var fsid: UInt64 = .max
    nonisolated(unsafe) static var zfs = ZFSIdentity(poolGUID: .max, vdevGUID: .max,
        bootDataset: .max, txg: .max, rootChecksum0: .max, rootChecksum1: .max,
        rootChecksum2: .max, rootChecksum3: .max)
}

private struct RootPartition: UFSWritableDevice {
    let sectors: UInt64

    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        VirtioBlock.readRoot(sector, into: &bytes)
    }

    func write(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        VirtioBlock.writeRoot(sector, from: bytes)
    }

    func flush() -> Bool { VirtioBlock.flushRoot() }
}

// One serialized VFS execution path, one root, no concurrent block requests.
enum NativeFiles {
    nonisolated(unsafe) private static var ufs: UFS2<RootPartition>?
    nonisolated(unsafe) private static var pool: ZFS?
    nonisolated(unsafe) private static var mounted = false
    nonisolated(unsafe) private static var readWrite = false
    static var active: Bool { unsafe mounted }
    static var zfs: Bool { unsafe pool != nil }
    static var writable: Bool {
        guard unsafe readWrite && VirtioBlock.attachRoot() != nil else { return false }
        return unsafe pool?.writable ?? true
    }

    static var ufsUsage: (block: UInt64, blocks: UInt64, free: UInt64, files: UInt64, available: UInt64)? {
        guard let fs = unsafe ufs, let usage = fs.usage() else { return nil }
        return (fs.fragmentSize, usage.blocks, usage.free, usage.files, usage.available)
    }

    static func start() -> Bool {
        guard let layout = VirtioBlock.attachRoot() else { return false }
        let disk = RootPartition(sectors: layout.sectors)
        guard unsafe layout.sectors == BootIdentity.sectors else {
            VirtioBlock.disconnect()
            return false
        }
        if layout.zfs {
            unsafe pool = ZFS.open(sectors: disk.sectors, read: VirtioBlock.readRoot)
            guard unsafe pool?.identity == BootIdentity.zfs else {
                unsafe pool = nil
                VirtioBlock.disconnect()
                return false
            }
            unsafe readWrite = pool?.writable == true
            Console.write("Mounted zroot/ROOT/default on / (zfs")
        } else {
            guard let fs = UFS2(disk), fs.fsid != 0, unsafe fs.fsid == BootIdentity.fsid else {
                VirtioBlock.disconnect()
                return false
            }
            unsafe ufs = fs
            unsafe readWrite = fs.writable()
            Console.write("Mounted /dev/vtbd0p2 on / (ufs")
        }
        unsafe mounted = true
        if writable { Console.write(", read/write)\n") }
        else { Console.write(", read-only)\n") }
        return true
    }
}

// BaseImage numbers remain stable for pinned executables. New vnodes
// share the same permission, descriptor, path walk and stat code. Keep
// them distinct from SBF1 indices (the image is < 1 GiB, 48 B/entry).
extension NativeFiles {
    private static let first = 1 << 26
    private struct Entry {
        var path = InlineArray<1024, UInt8>(repeating: 0)
        var count = 0
        var parent = 0
        var file: BaseImage.Metadata?
    }
    nonisolated(unsafe) private static var entries = InlineArray<1024, Entry>(repeating: Entry())
    nonisolated(unsafe) private static var used = 0
    nonisolated(unsafe) private static var misses = NativeMissCache()

    static func owns(_ i: Int) -> Bool { unsafe i >= first && i - first < used }

    static func path<T>(_ i: Int, _ body: (Span<UInt8>) -> T) -> T? {
        guard owns(i) else { return nil }
        let entry = unsafe entries[i - first]
        guard entry.count > 0 else { return nil }
        return body(entry.path.span.extracting(0..<entry.count))
    }

    static func stat(_ i: Int) -> BaseImage.Metadata? {
        guard owns(i) else { return nil }
        return unsafe entries[i - first].file
    }

    private static func metadata(_ path: Span<UInt8>, parent: Int) -> BaseImage.Metadata? {
        if let fs = unsafe ufs {
            guard let file = fs.lookup(path, follow: false), file.regular || file.directory || file.symlink,
                  file.size <= Int.max else { return nil }
            return .init(mode: file.mode, uid: file.uid, gid: file.gid, size: file.size,
                         inode: (1 << 32) + file.inode, links: file.links, mtime: file.mtime, parent: parent)
        }
        guard let file = unsafe pool?.info(path, read: VirtioBlock.readRoot), file.size <= Int.max else { return nil }
        return .init(mode: file.mode, uid: file.uid, gid: file.gid, size: file.size,
                     inode: (1 << 48) + file.object, links: 1, mtime: file.mtime, parent: parent)
    }

    private static func refresh(_ i: Int) -> Bool {
        guard let parent = stat(i)?.parent,
              let info = path(i, { metadata($0, parent: parent) }) ?? nil else { return false }
        unsafe entries[i - first].file = info
        return true
    }

    private static func component(_ parent: Int, _ name: Span<UInt8>) -> Entry? {
        guard active, !name.isEmpty, name.count <= 255, !name.equals("."), !name.equals("..") else { return nil }
        for i in 0..<name.count where name[i] == 0 || name[i] == 47 { return nil }
        var entry = Entry()
        guard BaseImage.path(parent, { path in
            guard path.count > 0, path[0] == 47, path.count + name.count + 1 < 1024 else { return false }
            for i in 0..<path.count { entry.path[i] = path[i] }
            entry.count = path.count
            if path.count > 1 { entry.path[entry.count] = 47; entry.count += 1 }
            return true
        }) == true else { return nil }
        for i in 0..<name.count { entry.path[entry.count + i] = name[i] }
        entry.count += name.count
        entry.parent = parent
        return entry
    }

    private static func register(_ candidate: Entry, known: BaseImage.Metadata? = nil) -> Int? {
        var entry = candidate
        let name = candidate.path.span.extracting(0..<candidate.count)
        let count = unsafe used
        for n in 0..<count {
            guard unsafe entries[n].parent == entry.parent && entries[n].count == entry.count else { continue }
            var match = true
            for j in 0..<name.count where unsafe entries[n].path[j] != name[j] { match = false; break }
            if match { return first + n }
        }
        guard count < 1024, let info = known ?? metadata(name, parent: entry.parent) else { return nil }
        entry.file = info
        unsafe entries[count] = entry
        unsafe used += 1
        return first + count
    }

    static func lookup(_ parent: Int, _ name: Span<UInt8>) -> Int? {
        guard unsafe !misses.contains(parent, name), let entry = component(parent, name) else { return nil }
        guard let i = register(entry) else {
            if unsafe used < 1024 && VirtioBlock.attachRoot() != nil { unsafe misses.insert(parent, name) }
            return nil
        }
        return i
    }

    static func visit(_ parent: Int, _ body: (Span<UInt8>, Int) -> Bool) {
        guard active else { return }
        func send(_ name: Span<UInt8>) -> Bool {
            if name.equals(".") || name.equals("..") || BaseImage.lookup(parent, name) != nil { return true }
            guard let i = lookup(parent, name) else { return true }
            return body(name, i)
        }
        _ = BaseImage.path(parent) { path in
            if let fs = unsafe ufs, let dir = fs.lookup(path, follow: false) {
                _ = fs.visit(dir) { name, _ in send(name) }
            } else if zfs {
                // Finish walking the pool before the caller can re-enter it.
                _ = unsafe pool?.visitCreated(in: path, read: VirtioBlock.readRoot) { name, file in
                    if BaseImage.lookup(parent, name) != nil { return true }
                    guard let entry = component(parent, name), file.size <= Int.max else { return true }
                    let info = BaseImage.Metadata(mode: file.mode, uid: file.uid, gid: file.gid,
                        size: file.size, inode: (1 << 48) + file.object, links: 1, mtime: file.mtime, parent: parent)
                    return register(entry, known: info) != nil
                }
                let count = unsafe used
                for n in 0..<count {
                    let entry = unsafe entries[n]
                    if entry.count == 0 || entry.parent != parent { continue }
                    let offset = path.count == 1 ? 1 : path.count + 1
                    if !body(entry.path.span.extracting(offset..<entry.count), first + n) { return }
                }
            }
        }
    }

    static func read(_ i: Int, offset: UInt64, into bytes: inout MutableSpan<UInt8>) -> Int? {
        guard let info = stat(i) else { return nil }
        if let fs = unsafe ufs {
            guard let file = fs.stat(info.inode - (1 << 32)) else { return nil }
            return fs.read(file, offset: offset, into: &bytes)
        }
        return path(i) { name -> Int? in
            guard let file = unsafe pool?.info(name, read: VirtioBlock.readRoot) else { return nil }
            return unsafe pool?.read(file, offset: offset, into: &bytes, read: VirtioBlock.readRoot)
        } ?? nil
    }

    static func contents<T>(_ index: Int, _ body: (Span<UInt8>) -> T) -> T? {
        guard let file = stat(index), file.size <= 65536 else { return nil }
        var buffer = InlineArray<65536, UInt8>(repeating: 0)
        var part = buffer.mutableSpan._consumingExtracting(0..<Int(file.size))
        guard file.size == 0 || read(index, offset: 0, into: &part) == Int(file.size) else { return nil }
        return body(part.span)
    }

    // Only the distribution installer replaces boot files. A second name
    // for a pinned binary must not bypass the immutable executable cache.
    static func editable(_ i: Int, directory: Bool) -> Bool {
        guard writable else { return false }
        if !directory {
            guard let info = stat(i), info.links == 1, info.mode & 0o176000 == 0o100000 else { return false }
        }
        return BaseImage.path(i) { path in
            !(path.equals("/boot") || (path.count >= 6 && path.extracting(0..<6).equals("/boot/")))
        } == true
    }

    static func create(_ parent: Int, _ name: Span<UInt8>, mode: UInt64, uid: UInt64, gid: UInt64) -> Int? {
        guard editable(parent, directory: true), unsafe used < 1024, let entry = component(parent, name) else { return nil }
        unsafe misses.remove(parent, name)
        if let fs = unsafe ufs {
            guard let dir = BaseImage.path(parent, { fs.lookup($0, follow: false) }) ?? nil,
                  fs.create(dir, name, mode: mode, uid: uid, gid: gid, now: now) != nil else { return nil }
        } else {
            let path = entry.path.span.extracting(0..<entry.count)
            guard unsafe pool?.create(path, mode: mode, uid: uid, gid: gid, read: VirtioBlock.readRoot,
                                      write: VirtioBlock.writeRoot, flush: VirtioBlock.flushRoot) != nil
            else { return nil }
        }
        return register(entry)
    }

    private static var now: UInt64 { FileTime.now?.seconds ?? 0 }

    static func write(_ i: Int, offset: UInt64, from bytes: Span<UInt8>) -> Int? {
        guard editable(i, directory: false), let info = stat(i) else { return nil }
        let count: Int
        if let fs = unsafe ufs {
            guard let file = fs.stat(info.inode - (1 << 32)),
                  let n = fs.write(file, offset: offset, from: bytes, now: now) else { return nil }
            count = n
        } else {
            count = min(bytes.count, 4096)
            guard let file = path(i, { name in unsafe pool?.info(name, read: VirtioBlock.readRoot) }) ?? nil,
                  unsafe pool?.write(file, offset: offset, from: bytes.extracting(0..<count),
                                    read: VirtioBlock.readRoot, write: VirtioBlock.writeRoot,
                                    flush: VirtioBlock.flushRoot) == true else { return nil }
        }
        return refresh(i) ? count : nil
    }

    static func truncate(_ i: Int, size: UInt64) -> Bool {
        guard editable(i, directory: false), let info = stat(i), size <= Int.max else { return false }
        if let fs = unsafe ufs {
            guard let file = fs.stat(info.inode - (1 << 32)),
                  fs.truncate(file, size: size, now: now) else { return false }
        } else {
            guard let file = path(i, { name in unsafe pool?.info(name, read: VirtioBlock.readRoot) }) ?? nil,
                  unsafe pool?.truncate(file, size: size, read: VirtioBlock.readRoot, write: VirtioBlock.writeRoot,
                                       flush: VirtioBlock.flushRoot) == true else { return false }
        }
        return refresh(i)
    }
}

#endif
