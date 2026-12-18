#if NATIVE_DISK && XFCE && PACKAGES
// The desktop uses the same mapping and writeback cache as other Xfce
// profiles. Here a cache slot names a real vnode, never a disk sector.
// Reconstruct it from directory entries at boot, including files written
// by FreeBSD. No persistent SwiftBSD directory database is needed.
enum NativeDesktop {
    static let active = VirtioBlock.attachRoot()?.packageSectors == 0
    private typealias Files = DataVolume.Files
    private typealias View = DataVolume.FileView
    private struct Binding {
        var node: Int32 = 0
        var dirty = false
    }
    nonisolated(unsafe) private static var slots = InlineArray<131072, Binding>(repeating: Binding())
    nonisolated(unsafe) private static var data = 0
    nonisolated(unsafe) private static var shadow = 0

    static func changed(_ i: Int) { unsafe slots[i].dirty = true }
    private static func node(_ i: Int) -> Int { unsafe Int(slots[i].node) }
    private static func bind(_ i: Int, _ file: Int) { unsafe slots[i].node = Int32(file) }

    private static func directory(_ node: Int) -> Bool {
        NativeFiles.stat(node).map { $0.mode & 0o170000 == 0o040000 } == true
    }

    private static func scan(_ source: Int, parent: Int, end: inout Int,
                             files: inout Files) -> Bool {
        var success = true
        NativeFiles.visit(source) { name, id in
            if parent == -4 && name.equals(".swiftbsd") { return true }
            guard let info = NativeFiles.stat(id), info.size <= DataVolume.maxFileSize,
                  end < DataVolume.slots.upperBound else { success = false; return false }
            let kind = info.mode & 0o170000
            if parent <= -7 && DataVolume.accountParent(parent) {
                guard kind == 0o100000 && info.uid == 0 && info.gid == 0,
                      name.equals("shells") || DataVolume.Account(name, temporary: false) != nil ||
                      DataVolume.Account(name, temporary: true) != nil else { success = false; return false }
            }
            var file = TemporaryFile()
            file.name = TemporaryFile.Name(name)
            file.parent = parent
            file.attributes = FilePermissions(uid: info.uid, gid: info.gid, mode: info.mode & 0o1777)
            let stamp = FileTime(seconds: info.mtime)
            file.times = FileTimes(access: stamp, modified: stamp, changed: stamp, birth: stamp)
            file.isDirectory = kind == 0o040000
            file.isSymlink = kind == 0o120000
            if !file.isDirectory {
                file.size = Int(info.size)
                if file.size > 0 { file.extent = -1 }
                if !file.isSymlink && info.links > 1 {
                    for j in DataVolume.firstSlot..<end where files[j].linked == nil {
                        if NativeFiles.stat(node(j))?.inode == info.inode {
                            file.linked = j
                            files[j].aliases += 1
                            file.size = 0
                            file.extent = 0
                            break
                        }
                    }
                }
            }
            files[end] = file
            bind(end, id)
            end += 1
            return true
        }
        return success
    }

    static func mount(_ files: inout DataVolume.Files) -> Int? {
        guard let root = NativeFiles.lookup(BaseImage.root, "data".utf8Span.span), directory(root),
              let etc = BaseImage.lookup(BaseImage.root, "etc".utf8Span.span),
              let overrides = NativeFiles.lookup(root, ".swiftbsd".utf8Span.span), directory(overrides),
              let protection = NativeFiles.stat(overrides), protection.uid == 0,
              protection.mode & 0o077 == 0 else { return nil }
        unsafe data = root
        unsafe shadow = overrides
        var end = DataVolume.firstSlot
        guard scan(root, parent: -4, end: &end, files: &files),
              scan(overrides, parent: -7 - etc, end: &end, files: &files) else { return nil }
        // Scan newly installed leaves in directories supplied by the
        // boot image, then walk newly created subtrees breadth first.
        for base in 0..<BaseImage.count {
            guard let info = BaseImage.stat(base), info.mode & 0o170000 == 0o040000,
                  let parent = DataVolume.localParent(base) else { continue }
            if !scan(base, parent: parent, end: &end, files: &files) { return nil }
        }
        var next = DataVolume.firstSlot
        while next < end {
            if files[next].isDirectory && !scan(node(next), parent: next, end: &end, files: &files) { return nil }
            next += 1
        }
        return end
    }

    static func read(_ i: Int, at offset: Int, into buffer: inout MutableSpan<UInt8>) -> Bool {
        let count = buffer.count
        return NativeFiles.read(node(i), offset: UInt64(offset), into: &buffer) == count
    }

    static func fill(_ i: Int, size: Int, at base: Int, _ bytes: borrowing PackagePayload) -> Bool {
        var block = InlineArray<65536, UInt8>(repeating: 0)
        var pos = 0
        while pos < size {
            let count = min(block.count, size - pos)
            var chunk = block.mutableSpan._consumingExtracting(0..<count)
            if !read(i, at: pos, into: &chunk) { return false }
            bytes.store(chunk.span, at: base + pos)
            pos += count
        }
        return true
    }

    // Write contiguous dirty runs. The UFS writer can allocate a complete
    // run in a single transaction. ZFS can return short log writes.
    private static func write(_ id: Int, offset: Int, _ input: Span<UInt8>) -> Bool {
        var done = 0
        while done < input.count {
            let tail = input.extracting(done...)
            guard let n = NativeFiles.write(id, offset: UInt64(offset + done), from: tail),
                  n > 0, n <= tail.count else { return false }
            done += n
        }
        return true
    }

    static func stream(_ i: Int, size: Int, offset: Int, input: Span<UInt8>) -> Bool {
        let id = node(i)
        guard id != 0, write(id, offset: offset, input), let current = NativeFiles.stat(id) else { return false }
        return current.size == size || NativeFiles.truncate(id, size: UInt64(size))
    }

    private static func parent(_ slot: Int) -> Int {
        if slot == -4 { return unsafe data }
        if slot <= -7 {
            if DataVolume.accountParent(slot) { return unsafe shadow }
            return -7 - slot
        }
        return slot >= DataVolume.firstSlot ? node(slot) : 0
    }

    private static func matches(_ id: Int, _ parent: Int, _ name: Span<UInt8>) -> Bool {
        guard NativeFiles.stat(id)?.parent == parent, let leaf = NativeFiles.name(id) else { return false }
        guard leaf.count == name.count else { return false }
        for i in 0..<name.count where leaf.bytes[i] != name[i] { return false }
        return true
    }

    private static func save(_ i: Int, _ file: TemporaryFile, in dir: Int,
                             _ bytes: borrowing PackagePayload) -> Bool {
        let leaf = file.name.bytes.span.extracting(0..<file.name.count)
        let attrs = file.attributes
        var id = node(i)
        if id != 0 && !matches(id, dir, leaf) {
            guard NativeFiles.rename(id, to: file.name, replacing: nil, into: dir) else { return false }
        }
        if id == 0 {
            let created: Int?
            if let source = file.linked {
                created = NativeFiles.link(node(source), in: dir, leaf)
            } else if file.isSymlink {
                guard file.extent >= 0, file.size > 0, file.size < 1024 else { return false }
                let start = DataVolume.offset(file.backing(i))
                created = bytes.withBytes(start..<(start + file.size)) {
                    NativeFiles.symlink(dir, leaf, $0, uid: attrs.uid, gid: attrs.gid)
                }
            } else {
                created = NativeFiles.create(dir, leaf, mode: attrs.mode & 0o777,
                                             uid: attrs.uid, gid: attrs.gid, folder: file.isDirectory)
            }
            guard let created else { return false }
            id = created
            bind(i, id)
        }
        if file.linked != nil || file.isSymlink { return true }
        if !file.isDirectory && file.extent >= 0 {
            let start = DataVolume.offset(file.backing(i))
            if file.size != 0 {
                guard bytes.withBytes(start..<(start + file.size), { write(id, offset: 0, $0) }) else { return false }
            }
            if NativeFiles.stat(id)?.size != UInt64(file.size) && !NativeFiles.truncate(id, size: UInt64(file.size)) {
                return false
            }
        }
        return NativeFiles.attributes(id, attrs)
    }

    static func commit(_ files: DataVolume.FileView, _ active: Range<Int>,
                       _ bytes: borrowing PackagePayload) -> Bool {
        // Retire disconnected leaves first, then empty directories. Slots
        // can be reused between sync calls, so check the old vnode type.
        for i in active.reversed() where unsafe slots[i].dirty && node(i) != 0 {
            let id = node(i)
            let file = files[i]
            let folder = directory(id)
            if file.name.count == 0 || folder != file.isDirectory {
                if !folder {
                    guard NativeFiles.remove(id, folder: false) else { return failure(id) }
                    bind(i, 0)
                }
            }
        }
        var again = true
        while again {
            again = false
            var progress = false
            for i in active.reversed() where unsafe slots[i].dirty && node(i) != 0 {
                let file = files[i]
                if (file.name.count == 0 || !file.isDirectory) && directory(node(i)) {
                    if NativeFiles.remove(node(i), folder: true) {
                        bind(i, 0)
                        progress = true
                    } else { again = true }
                }
            }
            if again && !progress { return false }
        }
        // Parents and hardlink sources may occupy higher-numbered slots.
        again = true
        while again {
            again = false
            var progress = false
            for i in active where unsafe slots[i].dirty {
                let item = files[i]
                if item.name.count > 0 {
                    let dir = parent(item.parent)
                    if dir == 0 || item.linked.map({ node($0) == 0 }) == true { again = true; continue }
                    guard save(i, item, in: dir, bytes) else {
                        Console.write("root write failed: ")
                        Console.writeName(item.name.bytes.span.extracting(0..<item.name.count))
                        Console.hex(UInt64(i))
                        return failure(dir)
                    }
                }
                unsafe slots[i].dirty = false
                progress = true
            }
            if again && !progress { return false }
        }
        return VirtioBlock.flushRoot()
    }

    private static func failure(_ id: Int) -> Bool {
        Console.write(" root cache sync failed at ")
        Console.hex(UInt64(id))
        Console.write("\n")
        return false
    }
}
#endif
