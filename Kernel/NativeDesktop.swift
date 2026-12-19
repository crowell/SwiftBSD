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
        var recycled = false
    }
    // Preserve the existing fast path and tmpfs layout. Beyond the
    // reserved prefix allocate one page at a time from private RAM.
    // The same page holds the inode, its disk binding and its hash link.
    // Frame geometry is fixed before the desktop root is attached.
    static let inlineLimit = 131072
    private struct Row: BitwiseCopyable {
        var file = TemporaryFile()
        var binding = Binding()
        var next: UInt32 = 0
    }
    private struct ExtensionRows {
        private var pages = UserSpace.SharedPages()
        private var end = NativeDesktop.inlineLimit
        private static var perPage: Int { 4096 / MemoryLayout<Row>.stride }
        private func offset(_ i: Int) -> Int {
            let n = i - NativeDesktop.inlineLimit
            return n / Self.perPage * 4096 + (n % Self.perPage) * MemoryLayout<Row>.stride
        }
        mutating func reserve(_ i: Int) -> Bool {
            if i < end { return true }
            let needed = (i - NativeDesktop.inlineLimit) / Self.perPage + 1
            guard pages.resize(needed) else { return false }
            // A zeroed page is not a Swift value. Initialize each row
            // before publishing it, including its enum discriminators.
            while end <= i {
                let index = end
                end += 1
                self[index] = Row()
            }
            return true
        }
        subscript(_ i: Int) -> Row {
            get {
                // firstVacant and shell setup may peek one past the last
                // allocated row. Do not charge a page for this read.
                if i >= end { return Row() }
                return pages.withChunk(at: offset(i), count: MemoryLayout<Row>.size) {
                    $0.withUnsafeBufferPointer { bytes in
                        unsafe UnsafeRawBufferPointer(bytes).load(as: Row.self)
                    }
                }!
            }
            set {
                precondition(i >= NativeDesktop.inlineLimit && i < end)
                let location = offset(i)
                let stored = withUnsafeBytes(of: newValue) { bytes in
                    unsafe pages.writeChunk(at: location, bytes: bytes.bindMemory(to: UInt8.self).span)
                }
                precondition(stored)
            }
        }
    }
    nonisolated(unsafe) private static var extra = ExtensionRows()
    static func reserve(_ i: Int) -> Bool {
        if i < inlineLimit { return true }
        return unsafe extra.reserve(i)
    }
    static func extraFile(_ i: Int) -> TemporaryFile { unsafe extra[i].file }
    static func setExtraFile(_ i: Int, _ file: TemporaryFile) { unsafe extra[i].file = file }
    static func extraLink(_ i: Int) -> UInt32 { unsafe extra[i].next }
    static func setExtraLink(_ i: Int, _ link: UInt32) { unsafe extra[i].next = link }
    private struct Bindings {
        private var initial = InlineArray<131072, Binding>(repeating: Binding())
        subscript(_ i: Int) -> Binding {
            get {
                if i < initial.count { return initial[i] }
                return unsafe extra[i].binding
            }
            set {
                if i < initial.count { initial[i] = newValue }
                else { unsafe extra[i].binding = newValue }
            }
        }
    }
    nonisolated(unsafe) private static var slots = Bindings()
    nonisolated(unsafe) private static var data = 0
    nonisolated(unsafe) private static var shadow = 0

    // Only descend into boot-image directories observed while walking
    // their physical parent. The rest are provided solely by the EFI
    // payload until the first package installs a child into one.
    nonisolated(unsafe) private static var present = UserSpace.SharedPages()
    private static func seen(_ base: Int) -> Bool {
        unsafe present.withChunk(at: base, count: 1) { $0[0] == 1 } == true
    }
    private static func mark(_ base: Int) {
        let one = InlineArray<1, UInt8>(repeating: 1)
        precondition(unsafe present.writeChunk(at: base, bytes: one.span))
    }
    private static func ensure(_ base: Int) -> Bool {
        var ancestors = InlineArray<64, Int>(repeating: 0)
        var index = base
        var count = 0
        while !seen(index) {
            guard count < ancestors.count, let info = BaseImage.stat(index),
                  info.parent < index, DataVolume.localParent(index) != nil else { return false }
            ancestors[count] = index
            count += 1
            index = info.parent
        }
        while count > 0 {
            count -= 1
            guard NativeFiles.materialize(ancestors[count]) else { return false }
            mark(ancestors[count])
        }
        return true
    }

    static func changed(_ i: Int) { unsafe slots[i].dirty = true }
    static func reuse(_ i: Int) {
        if node(i) != 0 { unsafe slots[i].recycled = true }
    }
    private static func disconnected(_ i: Int, _ file: TemporaryFile) -> Bool {
        unsafe slots[i].recycled || file.name.count == 0
    }
    private static func node(_ i: Int) -> Int { unsafe Int(slots[i].node) }
    private static func bind(_ i: Int, _ file: Int) {
        unsafe slots[i].node = Int32(file)
        unsafe slots[i].recycled = false
    }
    private static func bound(_ i: Int) -> Int {
        unsafe slots[i].recycled ? 0 : node(i)
    }

    // Streaming writes already refreshed the vnode even if its metadata
    // is dirty. A resident file may still have unpublished dirty pages.
    static func allocatedBlocks(_ i: Int, _ file: TemporaryFile) -> UInt64? {
        guard active, DataVolume.slots.contains(i),
              file.extent < 0 || (unsafe !slots[i].dirty),
              let info = NativeFiles.stat(bound(i)), info.size == file.size else { return nil }
        return info.allocatedBlocks
    }

    private static func directory(_ node: Int) -> Bool {
        NativeFiles.stat(node).map { $0.mode & 0o170000 == 0o040000 } == true
    }

    private static func scan(_ source: Int, parent: Int, end: inout Int,
                             files: inout Files) -> Bool {
        var success = true
        let complete = NativeFiles.visit(source, pinned: mark) { name, id in
            if parent == -4 && name.equals(".swiftbsd") { return true }
            guard let info = NativeFiles.stat(id), info.size <= DataVolume.maxFileSize,
                  end < DataVolume.slots.upperBound, reserve(end) else { success = false; return false }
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
        return success && complete
    }

    static func mount(_ files: inout DataVolume.Files) -> Int? {
        guard let root = NativeFiles.lookup(BaseImage.root, "data".utf8Span.span), directory(root),
              let etc = BaseImage.lookup(BaseImage.root, "etc".utf8Span.span),
              let overrides = NativeFiles.lookup(root, ".swiftbsd".utf8Span.span), directory(overrides),
              let protection = NativeFiles.stat(overrides), protection.uid == 0,
              protection.mode & 0o077 == 0 else { return nil }
        guard let usr = BaseImage.lookup(BaseImage.root, "usr".utf8Span.span),
              let local = BaseImage.lookup(usr, "local".utf8Span.span),
              unsafe present.resize((BaseImage.count + 4095) / 4096) else { return nil }
        mark(local)
        unsafe data = root
        unsafe shadow = overrides
        var end = DataVolume.firstSlot
        guard scan(root, parent: -4, end: &end, files: &files),
              scan(overrides, parent: -7 - etc, end: &end, files: &files) else { return nil }
        // Scan newly installed leaves in directories supplied by the
        // boot image, then walk newly created subtrees breadth first.
        for base in 0..<BaseImage.count {
            guard seen(base), let info = BaseImage.stat(base), info.mode & 0o170000 == 0o040000,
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
            let base = -7 - slot
            // Service state in /var has physical parents from base.txz.
            if DataVolume.localParent(base) == nil { return base }
            return ensure(base) ? base : 0
        }
        return slot >= DataVolume.firstSlot ? bound(slot) : 0
    }

    private static func matches(_ id: Int, _ parent: Int, _ name: Span<UInt8>) -> Bool {
        guard NativeFiles.stat(id)?.parent == parent, let leaf = NativeFiles.name(id) else { return false }
        guard leaf.count == name.count else { return false }
        for i in 0..<name.count where leaf.bytes[i] != name[i] { return false }
        return true
    }

    // A writable shared mapping remains a possible writer at every
    // barrier. Before appending an entire 64 KiB block to a finite ZIL,
    // compare it with the last committed view, including pending records.
    // Never use a checksum in place of byte equality. Leave new bytes
    // and ordinary small pwrite ranges on the direct path.
    @inline(never)
    private static func filterUnchanged(_ i: Int, size: Int, start: Int, range: Range<Int>,
                                        _ bytes: borrowing PackagePayload, _ pool: inout PackagePool) -> Bool {
        guard let prior = NativeFiles.stat(node(i)) else { return false }
        if prior.size == 0 { return true }
        let end = Int(min(UInt64(size), prior.size))
        var buffer = InlineArray<65536, UInt8>(repeating: 0)
        for block in range where pool.blocks[block].dirtyPages == .max {
            let offset = (block - range.lowerBound) * 65536
            if offset >= end { break }
            let n = min(65536, size - offset)
            // Partial pages straddling the old EOF must be rewritten.
            let length = n <= end - offset ? n : (end - offset) & ~4095
            if length == 0 { continue }
            var chunk = buffer.mutableSpan._consumingExtracting(0..<length)
            guard read(i, at: offset, into: &chunk) else { return false }
            let first = start + offset
            let old = chunk.span
            let unchanged = bytes.withBytes(first..<(first + length)) { current -> UInt16 in
                var same: UInt16 = 0
                for p in stride(from: 0, to: length, by: 4096) {
                    let page = p..<min(p + 4096, length)
                    if current.extracting(page).zfsEquals(old.extracting(page)) {
                        same |= UInt16(1) << (p / 4096)
                    }
                }
                return same
            }
            pool.blocks[block].dirtyPages &= ~unchanged
        }
        return true
    }

    private static func save(_ i: Int, _ file: TemporaryFile, in dir: Int,
                             _ bytes: borrowing PackagePayload, _ pool: inout PackagePool) -> Bool {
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
            // SQLite frequently changes one page in a much larger extent.
            // Coalesce adjacent dirty pages, clipping the last at EOF.
            let range = file.run
            if NativeFiles.zfs {
                guard filterUnchanged(i, size: file.size, start: start, range: range, bytes, &pool)
                    else { return false }
            }
            let base = range.lowerBound * 16
            let end = base + (file.size + 4095) / 4096
            var cursor = base
            while cursor < end {
                if cursor % 16 == 0 && pool.blocks[cursor / 16].dirtyPages == 0 {
                    cursor += 16
                    continue
                }
                if !pool.dirty(cursor) { cursor += 1; continue }
                let first = cursor
                while cursor < end && pool.dirty(cursor) { cursor += 1 }
                let low = (first - base) * 4096
                let high = min(file.size, (cursor - base) * 4096)
                guard bytes.withBytes((start + low)..<(start + high), { write(id, offset: low, $0) }) else { return false }
            }
            for block in range { pool.blocks[block].dirtyPages = 0 }
            if NativeFiles.stat(id)?.size != UInt64(file.size) && !NativeFiles.truncate(id, size: UInt64(file.size)) {
                return false
            }
        }
        return NativeFiles.attributes(id, attrs)
    }

    static func commit(_ files: DataVolume.FileView, _ active: Range<Int>,
                       _ bytes: borrowing PackagePayload, _ pool: inout PackagePool) -> Bool {
        // Retire disconnected leaves first, then empty directories. Slots
        // can be reused between sync calls, so check the old vnode type.
        for i in active.reversed() where unsafe slots[i].dirty && node(i) != 0 {
            let id = node(i)
            let file = files[i]
            let folder = directory(id)
            if disconnected(i, file) || folder != file.isDirectory {
                if !folder {
                    guard NativeFiles.remove(id, folder: false) else { return failure(id) }
                    bind(i, 0)
                }
            }
        }
        // A child may be moving out of a directory being removed. A
        // rename may be waiting for another rename to vacate its target.
        // Interleave both kinds of operation until all bindings settle.
        var again = true
        while again {
            again = false
            var progress = false
            for i in active.reversed() where unsafe slots[i].dirty && node(i) != 0 {
                let file = files[i]
                if (disconnected(i, file) || !file.isDirectory) && directory(node(i)) {
                    if NativeFiles.remove(node(i), folder: true) {
                        bind(i, 0)
                        progress = true
                    } else { again = true }
                }
            }
            for i in active where unsafe slots[i].dirty {
                let item = files[i]
                if disconnected(i, item) && node(i) != 0 { again = true; continue }
                if item.name.count > 0 {
                    let dir = parent(item.parent)
                    let leaf = item.name.bytes.span.extracting(0..<item.name.count)
                    if dir == 0 || item.linked.map({ bound($0) == 0 }) == true ||
                        NativeFiles.occupied(dir, leaf, except: node(i)) {
                        again = true
                        continue
                    }
                    guard save(i, item, in: dir, bytes, &pool) else {
                        Console.write("root write failed: ")
                        Console.writeName(item.name.bytes.span.extracting(0..<item.name.count))
                        Console.hex(UInt64(i))
                        return failure(dir)
                    }
                }
                unsafe slots[i].dirty = false
                unsafe slots[i].recycled = false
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
