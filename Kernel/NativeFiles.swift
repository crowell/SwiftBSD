#if NATIVE_DISK
// The EFI stage runs before the kernel clears .bss. Nonzero initializers
// put the identity in .data. No firmware addresses survive this handoff.
enum BootIdentity {
    #if !XFCE
    nonisolated(unsafe) static var usbBar: UInt64 = .max
    nonisolated(unsafe) static var usbSelector: UInt64 = .max
    nonisolated(unsafe) static var highFrames: UInt64 = .max
    nonisolated(unsafe) static var extraFrames: UInt64 = .max
    #endif
    nonisolated(unsafe) static var sectors: UInt64 = .max
    nonisolated(unsafe) static var separateLocal: UInt64 = .max
    nonisolated(unsafe) static var fsid: UInt64 = .max
    nonisolated(unsafe) static var zfs = ZFSIdentity(poolGUID: .max, vdevGUID: .max,
        bootDataset: .max, txg: .max, rootChecksum0: .max, rootChecksum1: .max,
        rootChecksum2: .max, rootChecksum3: .max)
}

private struct RootPartition: UFSWritableDevice {
    var maxWriteBytes: Int { 131072 }
    let sectors: UInt64
    #if hasFeature(Embedded)
    var independent = false
    private static let cache = SMP.Gate()
    private nonisolated(unsafe) static var epoch: UInt64 = 0
    private nonisolated(unsafe) static var writers = 0
    #endif
    #if !XFCE
    private nonisolated(unsafe) static var sectorsRead = NativeSectorCache()
    static var bufferBytes: UInt64 { unsafe sectorsRead.bufferBytes }
    #endif

    #if hasFeature(Embedded) && !XFCE
    private nonisolated(unsafe) static var group = UFSCommitGroup()

    func primary(_ sector: UInt64, _ bytes: Span<UInt8>, dirty: Bool) -> Bool {
        if sector == 128 && VirtioBlock.transport == .virtio {
            let deferred = Self.cache.write {
                if dirty { return unsafe Self.group.reuse(now: clock_ticks()) }
                return unsafe Self.group.stage(bytes, now: clock_ticks(), interval: SystemInfo.frequency / 100)
            }
            if deferred { return true }
        }
        return write(sector, from: bytes) && flush()
    }

    // Under exclusive volume or directory ownership. No cache lock spans I/O.
    func checkpoint(dueOnly: Bool) -> Bool {
        unsafe Self.group.checkpoint(now: clock_ticks(), interval: dueOnly ? SystemInfo.frequency / 100 : 0) {
            write(128, from: $0) && flush()
        }
    }
    #endif

    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        #if hasFeature(Embedded) && !XFCE
        if sector == 128 && bytes.count == 8192 && Self.cache.read({
            unsafe Self.group.read(into: &bytes)
        }) { return true }
        #endif
        #if hasFeature(Embedded)
        if independent {
            #if !XFCE
            // A cache miss may straddle an invalidation. Publish the fill
            // only when its entire read was outside every write interval.
            var generation: UInt64?
            if Self.cache.read({
                if unsafe Self.writers == 0 { generation = unsafe Self.epoch }
                return unsafe Self.sectorsRead.read(sector, into: &bytes)
            }) { return true }
            guard VirtioBlock.independentRead(sector, into: &bytes) else { return false }
            if let generation {
                Self.cache.write {
                    if unsafe generation == Self.epoch {
                        unsafe Self.sectorsRead.insert(sector, bytes.span)
                    }
                }
            }
            return true
            #else
            return VirtioBlock.independentRead(sector, into: &bytes)
            #endif
        }
        #endif
        #if !XFCE
        guard VirtioBlock.attachRoot() != nil else { return false }
        if unsafe Self.sectorsRead.read(sector, into: &bytes) { return true }
        #endif
        guard VirtioBlock.readRoot(sector, into: &bytes) else { return false }
        #if !XFCE
        unsafe Self.sectorsRead.insert(sector, bytes.span)
        #endif
        return true
    }

    func write(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        #if hasFeature(Embedded)
        NativeFiles.snapshotEpoch.advance()
        if independent {
            #if !XFCE
            Self.cache.write {
                unsafe Self.writers += 1
                unsafe Self.epoch &+= 1
                unsafe Self.sectorsRead.invalidate(sector, count: bytes.count)
            }
            defer { Self.cache.write { unsafe Self.writers -= 1 } }
            #endif
            guard VirtioBlock.independentWrite(sector, from: bytes) else { return false }
            #if !XFCE
            // The volume grant or the sole group coordinator owns metadata
            // writes. Include cylinder groups and indirect blocks while the writer
            // count still excludes fills which raced this submission.
            if bytes.count <= 65536 {
                Self.cache.write { unsafe Self.sectorsRead.insert(sector, bytes) }
            }
            #endif
            return true
        }
        #endif
        #if !XFCE
        // Invalidate before submission, including on a partial I/O failure.
        unsafe Self.sectorsRead.invalidate(sector, count: bytes.count)
        #endif
        guard VirtioBlock.writeRoot(sector, from: bytes) else { return false }
        #if !XFCE
        // The directory writer excludes independent reads and writes.
        // Reuse the exact completed metadata on the next transaction.
        if bytes.count <= 65536 { unsafe Self.sectorsRead.insert(sector, bytes) }
        #endif
        return true
    }

    #if hasFeature(Embedded)
    static func writeGroup(_ sectors: InlineArray<4, UInt64>, _ counts: InlineArray<4, Int>) -> Bool {
        NativeFiles.snapshotEpoch.advance()
        #if !XFCE
        cache.write {
            unsafe writers += 1
            unsafe epoch &+= 1
            for i in 0..<4 where sectors[i] != 0 {
                unsafe sectorsRead.invalidate(sectors[i], count: counts[i])
            }
        }
        defer { cache.write { unsafe writers -= 1 } }
        #endif
        return VirtioBlock.submitWrites(sectors, counts)
    }
    #endif

    func flush() -> Bool {
        #if hasFeature(Embedded)
        if independent { return VirtioBlock.independentFlush() }
        #endif
        return VirtioBlock.flushRoot()
    }
}

// One root. The directory writer excludes live transfers on the shared queue.
enum NativeFiles {
    nonisolated(unsafe) private static var ufs: UFS2<RootPartition>?
    nonisolated(unsafe) private static var pool: ZFS?
    nonisolated(unsafe) private static var mounted = false
    nonisolated(unsafe) private static var readWrite = false
    static var active: Bool { unsafe mounted }
    static var zfs: Bool { unsafe pool != nil }
    #if !XFCE
    static var bufferBytes: UInt64 { RootPartition.bufferBytes }
    #endif
    static var writable: Bool {
        guard unsafe readWrite && VirtioBlock.attachRoot() != nil else { return false }
        return unsafe pool?.writable ?? true
    }

    #if ZFS_ROTATION_TESTS && hasFeature(Embedded)
    // Disposable QEMU fixtures only. The test models a sector-atomic
    // device. An ordinary block driver does not promise this contract.
    static func rotateTestLog() -> Bool {
        guard let previous = unsafe pool?.pendingTransactions, previous > 0 else { return true }
        guard unsafe pool?.rotateLog(read: VirtioBlock.readRoot, write: VirtioBlock.writeRoot,
                                     flush: VirtioBlock.flushRoot, replaceHead: VirtioBlock.writeRoot) == true
            else { Console.write("ZFS test rotation refused\n"); return false }
        let now = unsafe pool!.pendingTransactions
        if previous > now {
            Console.write("ZFS test rotation reclaimed ")
            Console.hex(UInt64(previous - now))
            Console.write(" records\n")
        }
        return true
    }
    #endif

    static var zfsUsage: (blocks: UInt64, free: UInt64, available: UInt64)? {
        guard let total = unsafe pool?.totalBytes, let used = unsafe pool?.usedBytes,
              let remaining = unsafe pool?.remainingTransactions else { return nil }
        let free = total - min(used, total)
        // f_bfree reports physical space. f_bavail must also respect the
        // current writer's log budget. Small changes cost a record each.
        let budget = UInt64(remaining) * UInt64(ZFS.maxWriteSize)
        return (total / 512, free / 512, writable ? min(free, budget) / 512 : 0)
    }

    // Logical holes take no payload blocks. Reserve a high bit so
    // rounding up a byte count cannot overflow signed offsets.
    static var maximumFileSize: Int {
        let limit = Int.max / 2
        guard let fs = unsafe ufs else { return limit }
        return Int(min(UInt64(limit), fs.maximumFileSize))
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
            #if hasFeature(Embedded) && !ZFS_ROTATION_TESTS
            let validation: ZFSValidationRead? = ZFSValidationRead()
            #else
            let validation: ZFSValidationRead? = nil
            #endif
            unsafe pool = ZFS.open(sectors: disk.sectors, runtime: true, validationRead: validation,
                                   read: VirtioBlock.readRoot)
            guard unsafe pool?.identity == BootIdentity.zfs, VirtioBlock.attachRoot() != nil else {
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
            // The extra superblock read for writable() may have lost
            // the device. Publish neither a mount nor a stale transport.
            let canWrite = fs.writable()
            guard VirtioBlock.attachRoot() != nil else { return false }
            unsafe ufs = fs
            unsafe readWrite = canWrite
            Console.write("Mounted ")
            switch VirtioBlock.transport {
            case .virtio: Console.write("/dev/vtbd0p2")
            case .ahci: Console.write("/dev/ada0p2")
            case .nvme: Console.write("/dev/nda0p2")
            }
            Console.write(" on / (ufs")
        }
        unsafe mounted = true
        #if !XFCE
        guard loadAccounts() else { Console.failure("invalid installed account store") }
        #endif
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
    // Save only a component and its parent. A full path is reconstructed
    // into bounded scratch space only on demand. Zero is the chain terminator.
    private struct Entry {
        var leaf = TemporaryFile.Name()
        var file: BaseImage.Metadata?
        var generation: UInt64 = 0
        // A registry slot can be recycled while an old descriptor still
        // carries its numeric index. Never treat that descriptor as the new
        // vnode when preparing an SMP read snapshot.
        var incarnation: UInt64 = 0
        var next = 0
        var nextInode = 0
        var pins = 0
        #if !XFCE
        var retired: Int?
        #endif
    }

    // Page-local entries keep stable indices while the registry grows.
    // Only slots initialized by register() can ever be read. Reserve
    // the next slot before changing a directory on disk.
    private struct Registry {
        private var pages = UserSpace.SharedPages()
        private static var perPage: Int { 4096 / MemoryLayout<Entry>.stride }
        private func offset(_ index: Int) -> Int {
            index / Self.perPage * 4096 + index % Self.perPage * MemoryLayout<Entry>.stride
        }
        mutating func reserve(_ index: Int) -> Bool {
            let needed = index / Self.perPage + 1
            return needed <= pages.count || pages.resize(needed)
        }
        subscript(_ index: Int) -> Entry {
            get {
                pages.withChunk(at: offset(index), count: MemoryLayout<Entry>.size) {
                    $0.withUnsafeBufferPointer { bytes in
                        unsafe UnsafeRawBufferPointer(bytes).load(as: Entry.self)
                    }
                }!
            }
            set {
                let start = offset(index)
                let ok = withUnsafeBytes(of: newValue) { raw in
                    unsafe pages.writeChunk(at: start, bytes: raw.bindMemory(to: UInt8.self).span)
                }
                precondition(ok)
            }
        }
    }

    nonisolated(unsafe) private static var entries = Registry()
    nonisolated(unsafe) private static var buckets = InlineArray<4096, Int>(repeating: 0)
    nonisolated(unsafe) private static var inodes = InlineArray<4096, Int>(repeating: 0)
    nonisolated(unsafe) private static var listings = NativeListingCache()
    nonisolated(unsafe) private static var used = 0
    nonisolated(unsafe) private static var free = 0
    nonisolated(unsafe) private static var nextIncarnation: UInt64 = 0
    nonisolated(unsafe) private static var misses = NativeMissCache()

    static func owns(_ i: Int) -> Bool { unsafe i >= first && i - first < used }
    private static var space: Bool { unsafe free != 0 || entries.reserve(used) }

    static func stat(_ i: Int) -> BaseImage.Metadata? {
        guard owns(i) else { return nil }
        return unsafe entries[i - first].file
    }

    static func incarnation(_ i: Int) -> UInt64 {
        guard owns(i) else { return 0 }
        let item = unsafe entries[i - first]
        return item.file == nil ? 0 : item.incarnation
    }

    static func name(_ i: Int) -> TemporaryFile.Name? {
        guard stat(i) != nil else { return nil }
        return unsafe entries[i - first].leaf
    }

    static func pin(_ i: Int, _ delta: Int) {
        if owns(i) { unsafe entries[i - first].pins += delta }
    }

    static func pinned(_ i: Int) -> Bool { unsafe owns(i) && entries[i - first].pins != 0 }

    static func path<T>(_ i: Int, _ body: (Span<UInt8>) -> T) -> T? {
        var pending = InlineArray<1024, UInt8>(repeating: 0)
        var start = 1024
        var index = i
        while owns(index) {
            let item = unsafe entries[index - first]
            guard let info = item.file, item.leaf.count > 0, item.leaf.count < start else { return nil }
            start -= item.leaf.count
            for j in 0..<item.leaf.count { pending[start + j] = item.leaf.bytes[j] }
            start -= 1
            pending[start] = 47
            index = info.parent
        }
        if index != BaseImage.root {
            guard BaseImage.path(index, { base in
                guard base.count < start else { return false }
                start -= base.count
                for j in 0..<base.count { pending[start + j] = base[j] }
                return true
            }) == true else { return nil }
        }
        guard start > 0, start < 1024 else { return nil }
        return body(pending.span.extracting(start..<1024))
    }

    private static func component<T>(_ parent: Int, _ name: Span<UInt8>, _ body: (Span<UInt8>) -> T) -> T? {
        guard active, !name.isEmpty, name.count <= 255, !name.equals("."), !name.equals("..") else { return nil }
        for i in 0..<name.count where name[i] == 0 || name[i] == 47 { return nil }
        var bytes = InlineArray<1024, UInt8>(repeating: 0)
        var count = 0
        guard BaseImage.path(parent, { path in
            guard path.count > 0, path[0] == 47, path.count + name.count + 1 < 1024 else { return false }
            for i in 0..<path.count { bytes[i] = path[i] }
            count = path.count
            if count > 1 { bytes[count] = 47; count += 1 }
            return true
        }) == true else { return nil }
        for i in 0..<name.count { bytes[count + i] = name[i] }
        return body(bytes.span.extracting(0..<(count + name.count)))
    }

    private static func bucket(_ parent: Int, _ name: Span<UInt8>) -> Int {
        var hash = UInt32(truncatingIfNeeded: parent)
        for i in 0..<name.count { hash = (hash ^ UInt32(name[i])) &* 16777619 }
        return Int(hash & 4095)
    }

    private static func find(_ parent: Int, _ name: Span<UInt8>) -> Int? {
        var id = unsafe buckets[bucket(parent, name)]
        while id != 0 {
            let previous = id
            let item = unsafe entries[id - first]
            id = item.next
            if item.file?.parent != parent || item.leaf.count != name.count { continue }
            var equal = true
            for j in 0..<name.count where item.leaf.bytes[j] != name[j] { equal = false; break }
            if equal { return previous }
        }
        return nil
    }

    // An inode can gain its first alias at any time. Index every live
    // binding, including singletons, so hard links don't require walking
    // every registered file on each write. Renames keep their inode chain.
    private static func inodeBucket(_ inode: UInt64) -> Int { Int(inode & 4095) }

    private static func aliases(_ inode: UInt64, _ body: (Int, BaseImage.Metadata) -> Bool) -> Bool {
        var i = unsafe inodes[inodeBucket(inode)]
        while i != 0 {
            let item = unsafe entries[i - first]
            if let file = item.file, file.inode == inode, file.links != 0, !body(i, file) { return false }
            i = item.nextInode
        }
        return true
    }

    private static func register(_ name: Span<UInt8>, _ info: BaseImage.Metadata, generation: UInt64 = 0) -> Int? {
        guard space, !name.isEmpty, name.count <= 255, info.size <= Int.max,
              unsafe nextIncarnation < UInt64.max else { return nil }
        unsafe nextIncarnation += 1
        let incarnation = unsafe nextIncarnation
        let slot = bucket(info.parent, name)
        let i: Int
        if unsafe free != 0 {
            i = unsafe free
            unsafe free = entries[i - first].next
        } else {
            i = unsafe first + used
            unsafe used += 1
        }
        let key = inodeBucket(info.inode)
        let next = unsafe buckets[slot], nextInode = unsafe inodes[key]
        unsafe entries[i - first] = Entry(leaf: TemporaryFile.Name(name), file: info, generation: generation,
                                         incarnation: incarnation, next: next, nextInode: nextInode)
        unsafe buckets[slot] = i
        unsafe inodes[key] = i
        unsafe listings[info.parent] = nil
        return i
    }

    private enum Removal { case release, retire, move }

    private static func unlink(_ i: Int, _ action: Removal) {
        let item = unsafe entries[i - first]
        guard let info = item.file else { return }
        let slot = bucket(info.parent, item.leaf.bytes.span.extracting(0..<item.leaf.count))
        var current = unsafe buckets[slot], last = 0
        while current != 0 && current != i {
            last = current
            current = unsafe entries[current - first].next
        }
        guard current == i else { return }
        if last == 0 { unsafe buckets[slot] = item.next }
        else { unsafe entries[last - first].next = item.next }
        unsafe listings[info.parent] = nil
        // An empty directory can be unlinked and its slot reused as a
        // new parent. Its former listing must not follow that slot.
        if info.mode & 0o170000 == 0o040000 { unsafe listings[i] = nil }
        if action == .move { return }
        let key = inodeBucket(info.inode)
        current = unsafe inodes[key]
        last = 0
        while current != 0 && current != i {
            last = current
            current = unsafe entries[current - first].nextInode
        }
        precondition(current == i)
        if last == 0 { unsafe inodes[key] = item.nextInode }
        else { unsafe entries[last - first].nextInode = item.nextInode }
        if action == .release {
            let next = unsafe free
            unsafe entries[i - first] = Entry(next: next)
            unsafe free = i
        }
    }

    private static func metadata(_ file: UFSInode, _ parent: Int) -> BaseImage.Metadata {
        .init(mode: file.mode, uid: file.uid, gid: file.gid, size: file.size,
              inode: (1 << 32) + file.inode, links: file.links, mtime: file.mtime,
              parent: parent, allocatedBlocks: file.blocks,
              atime: file.atime, atimeNanos: file.atimeNanos, mtimeNanos: file.mtimeNanos)
    }

    private static func metadata(_ file: ZFSFile, _ parent: Int) -> BaseImage.Metadata {
        .init(mode: file.mode, uid: file.uid, gid: file.gid, size: file.size,
              inode: (1 << 48) + file.object, links: file.links, mtime: file.mtime,
              parent: parent, allocatedBlocks: file.allocatedBlocks,
              atime: file.atime, atimeNanos: file.atimeNanos, mtimeNanos: file.mtimeNanos)
    }

    private static func inode(_ i: Int, on fs: UFS2<RootPartition>) -> UFSInode? {
        guard let info = stat(i), let file = fs.stat(info.inode - (1 << 32)),
              unsafe file.generation == entries[i - first].generation else { return nil }
        return file
    }

    private static func directory(_ parent: Int, on fs: UFS2<RootPartition>) -> UFSInode? {
        if owns(parent) { return inode(parent, on: fs) }
        return BaseImage.path(parent, { fs.lookup($0, follow: false) }) ?? nil
    }

    // The exclusive path can reuse immutable blocks and published records
    // too. Mutation callbacks still use the device for export and tail
    // validation, including verification after a flush.
    private static func readStable(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        #if ZFS_ROTATION_TESTS
        VirtioBlock.readRoot(sector, into: &bytes)
        #else
        unsafe RootPartition(sectors: BootIdentity.sectors).read(sector, into: &bytes)
        #endif
    }

    private static func refresh(_ i: Int) -> Bool {
        guard let old = stat(i) else { return false }
        let info: BaseImage.Metadata
        if let fs = unsafe ufs {
            guard let file = inode(i, on: fs) else { return false }
            info = metadata(file, old.parent)
        } else {
            guard let file = path(i, { name in unsafe pool?.info(name, read: readStable) }) ?? nil
            else { return false }
            info = metadata(file, old.parent)
        }
        guard info.inode == old.inode, info.size <= Int.max else { return false }
        unsafe entries[i - first].file = info
        return true
    }

    private enum Change { case added, removed, unchanged }

    // On ZFS a child's name contributes one to its parent's size and
    // a subdirectory also contributes one link. These are the only
    // parent attributes changed by a namespace record. Apply its delta
    // to the registered vnode instead of recounting the entire log.
    private static func changed(_ parent: Int, _ change: Change, folder: Bool) {
        // Invalidate even for parents in the immutable boot index and
        // replacements which leave the child count unchanged.
        unsafe listings[parent] = nil
        guard let old = stat(parent) else { return }
        guard zfs else { _ = refresh(parent); return }
        if change == .unchanged { return }
        let add = change == .added
        guard add ? old.size < Int.max && old.links < UInt64.max : old.size > 2 && (!folder || old.links > 2)
            else { _ = refresh(parent); return }
        let size = add ? old.size + 1 : old.size - 1
        let links = folder ? (add ? old.links + 1 : old.links - 1) : old.links
        unsafe entries[parent - first].file = .init(mode: old.mode, uid: old.uid, gid: old.gid, size: size,
            inode: old.inode, links: links, mtime: old.mtime, parent: old.parent,
            allocatedBlocks: old.allocatedBlocks, atime: old.atime,
            atimeNanos: old.atimeNanos, mtimeNanos: old.mtimeNanos)
    }

    static func lookup(_ parent: Int, _ name: Span<UInt8>) -> Int? {
        guard active, unsafe !misses.contains(parent, name) else { return nil }
        if let i = find(parent, name) { return i }
        if let fs = unsafe ufs {
            if let dir = directory(parent, on: fs), let file = fs.lookup(dir, name),
               file.regular || file.directory || file.symlink {
                return register(name, metadata(file, parent), generation: file.generation)
            }
        } else if let file = component(parent, name, { path in unsafe pool?.info(path, read: readStable) }) ?? nil {
            return register(name, metadata(file, parent))
        }
        if VirtioBlock.attachRoot() != nil { unsafe misses.insert(parent, name) }
        return nil
    }

    // Only check live bindings. A lookup here would re-read every new
    // package leaf and cache a miss immediately before creating it.
    static func occupied(_ parent: Int, _ name: Span<UInt8>, except id: Int) -> Bool {
        guard let entry = find(parent, name) else { return false }
        return entry != id
    }

    // A freshly installed package can replace the visible name of a
    // boot file. The EFI reader has a protected original under /boot.
    // Older layouts still rely on the visible file for boot.
    private static func pinnedEntry(_ parent: Int, _ name: Span<UInt8>) -> Int? {
        guard let base = BaseImage.lookup(parent, name) else { return nil }
        #if XFCE && PACKAGES
        if unsafe BootIdentity.separateLocal == 1, DataVolume.localParent(parent) != nil,
           let info = BaseImage.stat(base), info.mode & 0o170000 != 0o040000 { return nil }
        #endif
        return base
    }

    @discardableResult
    static func visit(_ parent: Int, _ body: (Span<UInt8>, Int) -> Bool) -> Bool {
        visit(parent, replay: true, pinned: { _ in }, body)
    }

    // The desktop overlay explicitly asks to see pinned boot entries.
    // They have no native slot, so always walk the underlying directory.
    static func visit(_ parent: Int, pinned: (Int) -> Void,
                      _ body: (Span<UInt8>, Int) -> Bool) -> Bool {
        visit(parent, replay: false, pinned: pinned, body)
    }

    private static func visit(_ parent: Int, replay: Bool, pinned: (Int) -> Void,
                              _ body: (Span<UInt8>, Int) -> Bool) -> Bool {
        guard active else { return false }
        var valid = true
        if let fs = unsafe ufs {
            guard let dir = directory(parent, on: fs) else { return false }
            let complete = fs.visit(dir) { name, number in
                if name.equals(".") || name.equals("..") { return true }
                if let base = pinnedEntry(parent, name) { pinned(base); return true }
                if let i = find(parent, name) { return body(name, i) }
                guard let file = fs.stat(number), file.regular || file.directory || file.symlink,
                      let i = register(name, metadata(file, parent), generation: file.generation) else {
                    valid = false
                    return false
                }
                return body(name, i)
            }
            return complete && valid
        }
        // Finish walking the pool before the caller can re-enter it.
        // Fresh directories append their children consecutively during
        // boot. Start at the earliest observed child, including existing
        // entries and slots reused after an unlink. This avoids rescanning
        // every earlier package entry once for each new directory.
        // Subsequent getdirentries buffers for the same directory can
        // reuse its registered slots until this directory changes.
        let slots: Range<Int>
        if replay, let cached = unsafe listings[parent] {
            slots = cached
        } else {
            var lower = unsafe used, upper = 0
            guard BaseImage.path(parent, { path in
                unsafe pool?.visit(in: path, read: readStable) { name, file in
                    if let base = pinnedEntry(parent, name) {
                        pinned(base)
                        return true
                    }
                    guard let i = find(parent, name) ?? register(name, metadata(file, parent)) else {
                        valid = false
                        return false
                    }
                    lower = min(lower, i - first)
                    upper = max(upper, i - first + 1)
                    return true
                } == true
            }) == true, valid else { return false }
            slots = min(lower, upper)..<upper
            unsafe listings[parent] = slots
        }
        for n in slots {
            let item = unsafe entries[n]
            if item.file?.parent != parent || item.file?.links == 0 { continue }
            if !body(item.leaf.bytes.span.extracting(0..<item.leaf.count), first + n) { break }
        }
        return true
    }

    static func read(_ i: Int, offset: UInt64, into bytes: inout MutableSpan<UInt8>) -> Int? {
        guard let info = stat(i) else { return nil }
        #if !XFCE
        if let slot = unsafe entries[i - first].retired {
            guard offset <= info.size, UInt64(bytes.count) <= info.size - offset else { return nil }
            return readRetired(slot, offset: offset, into: &bytes)
        }
        #endif
        #if hasFeature(Embedded)
        // If a mapped prefix overlaps the request, satisfy the read from
        // shared frames first. A short read ends at the cache boundary.
        if let count = PosixSHM.access({ $0.readNative(info.inode, offset: offset, into: &bytes) }) {
            return count
        }
        #endif
        return readDisk(i, offset: offset, into: &bytes)
    }

    static func readDisk(_ i: Int, offset: UInt64, into bytes: inout MutableSpan<UInt8>) -> Int? {
        guard stat(i) != nil else { return nil }
        if let fs = unsafe ufs {
            guard let file = inode(i, on: fs) else { return nil }
            return fs.read(file, offset: offset, into: &bytes)
        }
        return path(i) { name -> Int? in
            guard let file = unsafe pool?.info(name, read: readStable) else { return nil }
            if file.symlink {
                guard offset == 0 else { return nil }
                return unsafe pool?.readLink(file, into: &bytes, read: readStable)
            }
            return unsafe pool?.read(file, offset: offset, into: &bytes, read: readStable)
        } ?? nil
    }

    static func contents<T>(_ index: Int, _ body: (Span<UInt8>) -> T) -> T? {
        guard let file = stat(index) else { return nil }
        func snapshot(_ bytes: inout MutableSpan<UInt8>) -> T? {
            // A live shared mapping can supply only the file prefix. Read
            // the rest from disk before exposing any bytes to the loader.
            var offset = 0
            while offset < bytes.count {
                var tail = bytes._mutatingExtracting(offset..<bytes.count)
                guard let n = read(index, offset: UInt64(offset), into: &tail),
                      n > 0, n <= tail.count else { return nil }
                offset += n
            }
            return body(bytes.span)
        }
        if file.size > 65536 { return UserSpace.withNativeBuffer(file.size, snapshot) ?? nil }
        var buffer = InlineArray<65536, UInt8>(repeating: 0)
        var part = buffer.mutableSpan._consumingExtracting(0..<Int(file.size))
        return snapshot(&part)
    }

    // Only the distribution installer replaces boot files. A second name
    // for a pinned binary must not bypass the immutable executable cache.
    static func editable(_ i: Int, directory: Bool, metadataOnly: Bool = false) -> Bool {
        writable && editablePath(i, directory: directory, metadataOnly: metadataOnly)
    }

    private static func editablePath(_ i: Int, directory: Bool, metadataOnly: Bool) -> Bool {
        if !directory {
            guard let info = stat(i) else { return false }
            #if !XFCE
            if unsafe info.parent == overrides { return false }
            #endif
            // A no-follow metadata operation names the symlink itself.
            // Do not relax the regular-file check for data writes.
            let link = metadataOnly && info.mode & 0o170000 == 0o120000 && info.links == 1
            guard link || info.mode & 0o176000 == 0o100000 else { return false }
            if info.links > 1 {
                // A link hidden by a pinned boot entry never enters the
                // registry. Require every link to be accounted for.
                var count: UInt64 = 0
                let allowed = aliases(info.inode) { _, alias in
                    guard editable(alias.parent, directory: true) else { return false }
                    count += 1
                    return true
                }
                guard allowed, count == info.links else { return false }
            }
        }
        return BaseImage.path(i) { path in
            !(path.equals("/boot") || (path.count >= 6 && path.extracting(0..<6).equals("/boot/")))
        } == true
    }

    static func create(_ parent: Int, _ name: Span<UInt8>, mode: UInt64, uid: UInt64, gid: UInt64,
                       folder: Bool) -> Int? {
        guard editable(parent, directory: true), space, find(parent, name) == nil,
              component(parent, name, { _ in true }) == true else { return nil }
        unsafe misses.remove(parent, name)
        if let fs = unsafe ufs {
            guard let dir = directory(parent, on: fs) else { return nil }
            let created = folder ? fs.mkdir(dir, name, mode: mode, uid: uid, gid: gid, now: now)
                                 : fs.create(dir, name, mode: mode, uid: uid, gid: gid, now: now)
            guard let file = created else { return nil }
            if owns(parent) { _ = refresh(parent) }
            return register(name, metadata(file, parent), generation: file.generation)
        }
        guard let file = component(parent, name, { path in
            if folder {
                return unsafe pool?.mkdir(path, mode: mode, uid: uid, gid: gid, read: VirtioBlock.readRoot,
                                          write: VirtioBlock.writeRoot, flush: VirtioBlock.flushRoot)
            }
            return unsafe pool?.create(path, mode: mode, uid: uid, gid: gid, read: VirtioBlock.readRoot,
                                       write: VirtioBlock.writeRoot, flush: VirtioBlock.flushRoot)
        }) ?? nil else { return nil }
        changed(parent, .added, folder: folder)
        return register(name, metadata(file, parent))
    }

    private static func refreshAliases(_ inode: UInt64) -> Bool {
        aliases(inode) { i, _ in refresh(i) }
    }

    static func remove(_ i: Int, folder: Bool) -> Bool {
        guard let info = stat(i), editable(info.parent, directory: true),
              let leaf = name(i), !pinned(i) else { return false }
        let name = leaf.bytes.span.extracting(0..<leaf.count)
        unsafe misses.remove(info.parent, name)
        if let fs = unsafe ufs {
            guard let dir = directory(info.parent, on: fs), let file = inode(i, on: fs),
                  fs.lookup(dir, name)?.inode == file.inode else { return false }
            guard folder ? fs.rmdir(dir, name, now: now) : fs.remove(dir, name, now: now) else { return false }
        } else {
            guard path(i, { path in
                if folder {
                    return unsafe pool?.rmdir(path, read: VirtioBlock.readRoot, write: VirtioBlock.writeRoot,
                                              flush: VirtioBlock.flushRoot) == true
                }
                return unsafe pool?.unlink(path, read: VirtioBlock.readRoot, write: VirtioBlock.writeRoot,
                                           flush: VirtioBlock.flushRoot) == true
            }) == true else { return false }
        }
        unlink(i, .release)
        changed(info.parent, .removed, folder: folder)
        return folder || info.links == 1 || refreshAliases(info.inode)
    }

    static func rename(_ i: Int, to leaf: TemporaryFile.Name, replacing target: Int?, into parent: Int? = nil,
                       retainTarget: Bool = false) -> Bool {
        guard let info = stat(i), let old = name(i), editable(info.parent, directory: true) else { return false }
        let destination = parent ?? info.parent
        guard editable(destination, directory: true) else { return false }
        let from = old.bytes.span.extracting(0..<old.count)
        let to = leaf.bytes.span.extracting(0..<leaf.count)
        guard component(destination, to, { _ in true }) == true,
              find(destination, to) == target else { return false }
        if let target {
            guard let meta = stat(target) else { return false }
            if meta.inode == info.inode { return true }
            guard !pinned(target), (meta.mode & 0o170000 == 0o040000) == (info.mode & 0o170000 == 0o040000)
                else { return false }
        }
        unsafe misses.remove(destination, to)
        unsafe misses.remove(info.parent, from)
        if let fs = unsafe ufs {
            guard let dir = directory(info.parent, on: fs), let file = inode(i, on: fs),
                  fs.lookup(dir, from)?.inode == file.inode else { return false }
            guard let dest = directory(destination, on: fs) else { return false }
            if let target {
                guard let victim = inode(target, on: fs),
                      fs.lookup(dest, to)?.inode == victim.inode else { return false }
            } else if fs.lookup(dest, to) != nil { return false }
            guard fs.rename(dir, from, into: dest, to: to, now: now) else { return false }
        } else {
            guard path(i, { source in
                component(destination, to) { destination in
                    unsafe pool?.rename(source, to: destination, read: VirtioBlock.readRoot,
                                        write: VirtioBlock.writeRoot, flush: VirtioBlock.flushRoot) == true
                } == true
            }) == true else { return false }
        }
        if let target, let meta = stat(target) {
            unlink(target, retainTarget ? .retire : .release)
            if meta.links > 1 && meta.mode & 0o170000 != 0o040000 { _ = refreshAliases(meta.inode) }
        }
        unlink(i, .move)
        let slot = bucket(destination, to)
        let next = unsafe buckets[slot]
        unsafe entries[i - first].file = .init(mode: info.mode, uid: info.uid, gid: info.gid, size: info.size,
            inode: info.inode, links: info.links, mtime: info.mtime, parent: destination,
            allocatedBlocks: info.allocatedBlocks, atime: info.atime,
            atimeNanos: info.atimeNanos, mtimeNanos: info.mtimeNanos)
        unsafe entries[i - first].leaf = leaf
        unsafe entries[i - first].next = next
        unsafe buckets[slot] = i
        let folder = info.mode & 0o170000 == 0o040000
        changed(info.parent, destination == info.parent && target == nil ? .unchanged : .removed, folder: folder)
        if destination != info.parent {
            changed(destination, target == nil ? .added : .unchanged, folder: folder)
        }
        // The swap has already committed. The caller must finish detaching
        // an open predecessor even if rereading the new metadata fails.
        return refresh(i) || retainTarget
    }

    #if XFCE && PACKAGES
    // Use the same directory key as the boot cache. The physical directory
    // must not also appear as a second, independently editable vnode.
    static func materialize(_ index: Int) -> Bool {
        guard let info = BaseImage.stat(index), DataVolume.localParent(index) != nil,
              info.mode & 0o170000 == 0o040000, !owns(index) else { return false }
        return BaseImage.path(index) { path in
            var start = path.count
            while start > 0 && path[start - 1] != 47 { start -= 1 }
            let name = path.extracting(start...)
            guard BaseImage.lookup(info.parent, name) == index,
                  let entry = create(info.parent, name, mode: info.mode & 0o777,
                                     uid: info.uid, gid: info.gid, folder: true) else { return false }
            unlink(entry, .release)
            return true
        } == true
    }
    #endif

    static func link(_ i: Int, in parent: Int, _ name: Span<UInt8>) -> Int? {
        guard editable(i, directory: false), let info = stat(i), editable(parent, directory: true),
              space, find(parent, name) == nil else { return nil }
        if let fs = unsafe ufs {
            guard let file = inode(i, on: fs), file.regular, let dir = directory(parent, on: fs),
                  fs.link(file, in: dir, name, now: now) else { return nil }
        } else {
            guard path(i, { source in
                component(parent, name) { target in
                    unsafe pool?.link(source, to: target, read: VirtioBlock.readRoot,
                                      write: VirtioBlock.writeRoot, flush: VirtioBlock.flushRoot,
                                      aliasesVerified: info.links > 1) == true
                } == true
            }) == true else { return nil }
        }
        // The name is on disk even if an alias cannot be read back.
        changed(parent, .added, folder: false)
        guard refreshAliases(info.inode) else { return nil }
        unsafe misses.remove(parent, name)
        return lookup(parent, name)
    }

    static func symlink(_ parent: Int, _ name: Span<UInt8>, _ target: Span<UInt8>,
                        uid: UInt64, gid: UInt64) -> Int? {
        guard editable(parent, directory: true), space, find(parent, name) == nil else { return nil }
        unsafe misses.remove(parent, name)
        if zfs {
            guard let file = component(parent, name, { path in
                unsafe pool?.symlink(path, target: target, uid: uid, gid: gid, read: VirtioBlock.readRoot,
                                     write: VirtioBlock.writeRoot, flush: VirtioBlock.flushRoot)
            }) ?? nil else { return nil }
            changed(parent, .added, folder: false)
            return register(name, metadata(file, parent))
        }
        guard let fs = unsafe ufs, let dir = directory(parent, on: fs),
              let file = fs.symlink(dir, name, target: target, uid: uid, gid: gid, now: now) else { return nil }
        if owns(parent) { _ = refresh(parent) }
        return register(name, metadata(file, parent), generation: file.generation)
    }

    static func attributes(_ i: Int, _ attrs: FilePermissions) -> Bool {
        guard let info = stat(i) else { return false }
        let mode = attrs.mode & 0o1777
        if info.mode & 0o1777 == mode && info.uid == attrs.uid && info.gid == attrs.gid { return true }
        guard editable(i, directory: info.mode & 0o170000 == 0o040000, metadataOnly: true) else { return false }
        if zfs {
            guard path(i, { path in
                unsafe pool?.setattr(path, mode: mode, uid: attrs.uid, gid: attrs.gid, read: VirtioBlock.readRoot,
                                     write: VirtioBlock.writeRoot, flush: VirtioBlock.flushRoot,
                                     aliasesVerified: info.links > 1) != nil
            }) == true else { return false }
        } else {
            guard let fs = unsafe ufs, let file = inode(i, on: fs),
                  fs.setattr(file, mode: mode, uid: attrs.uid, gid: attrs.gid, now: now) else { return false }
        }
        return info.links > 1 && info.mode & 0o170000 == 0o100000 ? refreshAliases(info.inode) : refresh(i)
    }

    static func setTimes(_ i: Int, access: FileTime?, modified: FileTime?, now: FileTime) -> Bool {
        guard let info = stat(i),
              editable(i, directory: info.mode & 0o170000 == 0o040000, metadataOnly: true) else { return false }
        let atime = access.map { ($0.seconds, $0.nanos) }
        let mtime = modified.map { ($0.seconds, $0.nanos) }
        if let fs = unsafe ufs {
            guard let file = inode(i, on: fs),
                  fs.setTimes(file, access: atime, modified: mtime, now: (now.seconds, now.nanos)) else { return false }
        } else {
            guard path(i, { path in
                unsafe pool?.setTimes(path, access: atime, modified: mtime, read: VirtioBlock.readRoot,
                                      write: VirtioBlock.writeRoot, flush: VirtioBlock.flushRoot,
                                      aliasesVerified: info.links > 1) != nil
            }) == true else { return false }
        }
        return refreshPayload(i)
    }

    private static var now: UInt64 { FileTime.now?.seconds ?? 0 }

    static func write(_ i: Int, offset: UInt64, from bytes: Span<UInt8>) -> Int? {
        guard let n = writeDisk(i, offset: offset, from: bytes) else { return nil }
        #if hasFeature(Embedded)
        if let info = stat(i) {
            PosixSHM.access { $0.wroteNative(info.inode, offset: offset, from: bytes.extracting(0..<n)) }
        }
        #endif
        return n
    }

    #if hasFeature(Embedded)
    // Snapshot creation holds the directory writer, excluding all live
    // transfers. Invalidate before every UFS submission (even on failure)
    // and before publishing a shared mapping that could bypass disk I/O.
    // Scheduling other threads alone cannot change the copied file bytes.
    static let snapshotEpoch = SMP.Epoch()

    private typealias Root = UFS2<RootPartition>
    struct Transfer {
        let number: UInt64
        let index: Int
        let offset: UInt64
        let count: Int
        let generation: UInt64
        var size: UInt64
        var needsDrain = false
        var growing: Bool { offset + UInt64(count) > size }
    }

    // Only this CPU may consume its pending EOF. Other CPUs fail the
    // inode claim and retry after exclusive dispatch drains all windows.
    static func logicalSize(_ i: Int, cpu: Int) -> UInt64? {
        if let prior = unsafe windows[cpu], prior.index == i && prior.growing {
            return prior.offset + UInt64(prior.count)
        }
        return stat(i)?.size
    }

    // Under the metadata ticket. Keep writes to aliases requiring
    // registry-wide refresh on the directory writer.
    static func claim(_ i: Int, incarnation id: UInt64, cpu: Int, position: Int, length: Int,
                      writing: Bool) -> Transfer? {
        guard let info = stat(i), position >= 0, let size = logicalSize(i, cpu: cpu),
              size <= Int.max, writing || position < Int(size), id != 0, incarnation(i) == id,
              info.mode & 0o170000 == 0o100000, VirtioBlock.independentRoot,
              !PosixSHM.access({ $0.hasNative(info.inode) }) else { return nil }
        #if !XFCE
        if retired(i) { return nil }
        #endif
        // The first tiny UFS read must reach ordinary dispatch to prime
        // the per-job snapshot. Live reads would keep consuming the hint
        // before the scheduler could issue it to all pinned readers.
        if !writing && info.size <= 256 && (unsafe ufs != nil) { return nil }
        let count = writing ? length : min(length, Int(size) - position)
        if writing {
            guard unsafe readWrite, info.links == 1, position <= Int.max - count,
                  editablePath(i, directory: false, metadataOnly: false) else { return nil }
        }
        guard SMP.claim(.native(info.inode), cpu: cpu) else { return nil }
        // An extractor alternates reads of the archive with appends to
        // its output. Reading a different inode can leave the output
        // reserved. All aliases of the output still require writeback.
        let pending = unsafe windows[cpu]?.number
        let conflict = writing ? pending != nil : pending == info.inode
        return unsafe Transfer(number: info.inode, index: i, offset: UInt64(position),
                               count: count, generation: entries[i - first].generation, size: info.size,
                               needsDrain: conflict || failedWriteback)
    }

    // A single mounted volume. Only operations which change UFS allocation
    // or append to the pool's single ZIL need its exclusive grant.
    private static let volume = SMP.Gate()

    // A dirty interval reserves one inode across traps. A directory
    // writer drains all intervals before it can truncate, rename or map
    // a file. No user pointer or lock survives a return to user mode.
    nonisolated(unsafe) private static var windows = InlineArray<4, Transfer?>(repeating: nil)
    nonisolated(unsafe) private static var failedWriteback = false

    // Called under the metadata ticket. Another CPU must retry through
    // exclusive dispatch, which drains every interval before looking up
    // the inode. The owning CPU drains before a conflicting live call.
    static func available(_ number: UInt64, cpu: Int) -> Bool {
        for i in 0..<4 where i != cpu && (unsafe windows[i]?.number) == number { return false }
        return true
    }

    static var writebackOK: Bool { SMP.metadata { unsafe !failedWriteback } }

    // Reserve enough room for one full interval per CPU in the one ZIL.
    // Each live direct write must leave this reserve intact. A near-full
    // pool drains to the serial path with normal partial-write accounting.
    private static var reserve: Int { 4 * (1 + (VirtioBlock.intervalBytes - 1) / ZFS.maxWriteSize) }

    // An in-place UFS overwrite must lie in one allocated block. ZFS
    // uses immediate log records and reserves capacity for each CPU.
    // A directory change cannot invalidate either proof before writeback.
    private static func canBuffer(_ t: Transfer) -> Bool {
        if let fs = unsafe ufs?.usingQueue({ $0.independent = true }) {
            return volume.read {
                guard let file = fs.stat(t.number - (1 << 32)), file.generation == t.generation,
                      file.size == t.size else { return false }
                return fs.canOverwrite(.init(file: file, offset: t.offset, count: UInt64(t.count)))
            }
        }
        return withTransferPath(t) { name in
            volume.write {
                guard unsafe pool?.reserveWrites(reserve) == true, var view = unsafe pool,
                      let file = view.info(name, read: readPublished),
                      file.object + (1 << 48) == t.number, file.size == t.size else { return false }
                return view.canOverwrite(file, read: readPublished)
            }
        } ?? false
    }

    private static var intervalMask: UInt64 { UInt64(VirtioBlock.intervalBytes - 1) }

    // Use the low offset bits as the buffer index, so a write can extend
    // either end without moving accepted bytes. Never bridge a gap.
    private static func buffer(_ t: Transfer, _ cpu: Int, _ vm: Int, _ address: UInt64) -> Bool {
        let end = t.offset + UInt64(t.count)
        let mask = intervalMask
        guard UInt64(t.count) <= mask + 1 else { return false }
        let prior = SMP.metadata { unsafe windows[cpu] }
        var first = t.offset, limit = end
        if let old = prior {
            let stop = old.offset + UInt64(old.count)
            guard old.index == t.index, old.number == t.number, old.size == t.size,
                  old.generation == t.generation, t.offset <= stop, end >= old.offset else { return false }
            first = min(old.offset, first)
            limit = max(stop, limit)
        }
        guard first & ~mask == (limit - 1) & ~mask else { return false }
        if limit > t.size {
            // Admit contiguous EOF writes only. Never turn a proven
            // in-place overwrite into an unreserved allocation.
            guard first == t.size else { return false }
            if prior == nil {
                // A complete interval cannot absorb another append.
                guard end & mask != 0 else { return false }
                if let fs = unsafe ufs?.usingQueue({ $0.independent = true }) {
                    return volume.read {
                        guard let file = fs.stat(t.number - (1 << 32)), file.generation == t.generation,
                              file.size == t.size,
                              fs.canAppend(file, windows: 4, interval: mask + 1) else { return false }
                        return stage(t, cpu, vm, address, first, limit)
                    }
                }
            }
        } else {
            guard t.size > 256 else { return false }
            if let fs = unsafe ufs {
                guard first % 512 == 0, limit % 512 == 0,
                      limit - first <= fs.blockSize - first % fs.blockSize else { return false }
            }
        }
        if prior == nil && !canBuffer(t) { return false }
        return stage(t, cpu, vm, address, first, limit)
    }

    private static func stage(_ t: Transfer, _ cpu: Int, _ vm: Int, _ address: UInt64,
                              _ first: UInt64, _ limit: UInt64) -> Bool {
        guard UserSpace.residentInput(vm, address, t.count, { bytes in
            VirtioBlock.bufferWrite(cpu, offset: Int(t.offset & intervalMask), from: bytes)
        }) else { return false }
        if t.size <= 256 { snapshotEpoch.advance() }
        SMP.metadata {
            unsafe windows[cpu] = Transfer(number: t.number, index: t.index, offset: first,
                count: Int(limit - first), generation: t.generation, size: t.size)
        }
        return true
    }

    static func sync(_ cpu: Int, inode: UInt64) -> Bool {
        // A successful drain returns after the clean UFS superblock
        // barrier or the ZIL barrier and readback. Only that same inode
        // may use this commit to satisfy the caller's sync request.
        let committing = SMP.metadata { unsafe windows[cpu]?.number == inode }
        return drain(cpu) && checkpoint(live: true) && (committing || VirtioBlock.independentFlush())
    }

    static func checkpoint(live: Bool = false, dueOnly: Bool = false) -> Bool {
        #if !XFCE
        guard unsafe ufs != nil else { return true }
        let device = unsafe RootPartition(sectors: BootIdentity.sectors, independent: live)
        let ok = live ? volume.write { device.checkpoint(dueOnly: dueOnly) } :
            device.checkpoint(dueOnly: dueOnly)
        if !ok {
            SMP.metadata {
                unsafe failedWriteback = true
                unsafe readWrite = false
            }
        }
        return ok
        #else
        return true
        #endif
    }

    static func drain(_ slot: Int) -> Bool {
        guard let t = SMP.metadata({ unsafe windows[slot] }) else { return writebackOK }
        let cpu = Int(smp_cpu_id())
        var result: ResultCode?
        VirtioBlock.withBufferedWrite(slot, offset: Int(t.offset & intervalMask), count: t.count) { bytes in
            result = writeTransfer(t, cpu: cpu, bytes: bytes, deferred: true)
        }
        let ok: Bool
        if case .value(let count) = result { ok = count == UInt64(t.count) } else { ok = false }
        return SMP.metadata {
            unsafe windows[slot] = nil
            if !ok {
                unsafe failedWriteback = true
                unsafe readWrite = false
            }
            return unsafe !failedWriteback
        }
    }

    // Called only after all shared grants have drained. This covers close,
    // fork, mmap, nonresident I/O, explicit sync, exit and reboot.
    static func finishWrites() {
        for i in 0..<4 where unsafe windows[i] != nil { _ = drain(i) }
        _ = checkpoint(dueOnly: true)
    }

    static func transfer(_ t: Transfer, cpu: Int, vm: Int, address: UInt64, writing: Bool,
                         synchronous: Bool) -> ResultCode? {
        if writing && !synchronous && buffer(t, cpu, vm, address) { return .value(UInt64(t.count)) }
        // Only this CPU can acquire a new interval under the shared
        // grant. The claim already checked for a conflicting owner.
        var t = t
        if t.needsDrain {
            guard drain(cpu), let size = SMP.metadata({ stat(t.index)?.size }) else { return .error(5) }
            t.size = size
            if writing && !synchronous && buffer(t, cpu, vm, address) { return .value(UInt64(t.count)) }
        }
        if !writing {
            if let fs = unsafe ufs?.usingQueue({ $0.independent = true }) {
                return volume.read {
                    guard let file = fs.stat(t.number - (1 << 32)), file.generation == t.generation,
                          file.regular, file.size == t.size else { return .error(5) }
                    var count: Int?
                    guard UserSpace.residentOutput(vm, address, t.count, { bytes in
                        SMP.started(.fileRead)
                        count = fs.read(file, offset: t.offset, into: &bytes)
                        SMP.finished(.fileRead)
                    }) else { return nil }
                    guard let count else { return .error(5) }
                    return .value(UInt64(count))
                }
            }
            return readZFS(t, vm: vm, address: address)
        }
        var result: ResultCode?
        guard UserSpace.residentInput(vm, address, t.count, { bytes in
            result = writeTransfer(t, cpu: cpu, bytes: bytes, deferred: false)
        }) else { return nil }
        if synchronous, case .value = result, !checkpoint(live: true) { return .error(5) }
        return result
    }

    private static func writeTransfer(_ t: Transfer, cpu: Int, bytes: Span<UInt8>,
                                      deferred: Bool) -> ResultCode? {
        guard let fs = unsafe ufs?.usingQueue({ $0.independent = true }) else {
            return writeZFS(t, bytes: bytes, deferred: deferred)
        }
        let count = UInt64(t.count)
        let existing = t.offset % 512 == 0 && count % 512 == 0 &&
            count <= fs.blockSize - t.offset % fs.blockSize && t.offset + count <= t.size
        if !existing {
            return volume.write {
                // A direct allocation must not spend another CPU's space.
                // Retry it after exclusive dispatch drains the reservations.
                if !deferred && SMP.metadata({
                    for i in 0..<4 where unsafe windows[i]?.growing == true { return true }
                    return false
                }) { return nil }
                return writeUFS(fs, t, cpu: cpu, bytes: bytes, allocate: true)
            }
        }
        return volume.read { writeUFS(fs, t, cpu: cpu, bytes: bytes, allocate: false) }
    }

    private static func writeUFS(_ fs: Root, _ t: Transfer, cpu: Int, bytes: Span<UInt8>,
                                 allocate: Bool) -> ResultCode? {
        guard let file = fs.stat(t.number - (1 << 32)), file.generation == t.generation, file.regular,
              file.size == t.size, SMP.metadata({ unsafe readWrite }) else { return .error(5) }
        let outcome: Root.SectorPairResult
        if allocate {
            outcome = fs.write(file, offset: t.offset, from: bytes, now: now) == t.count ?
                .committed : .failed
        } else {
            outcome = overwrite(fs, cpu, .init(file: file, offset: t.offset, count: UInt64(t.count)), bytes)
        }
        switch outcome {
        case .unavailable: return nil
        case .failed:
            if allocate && !fs.writable() { SMP.metadata { unsafe readWrite = false } }
            return .error(5)
        case .committed:
            guard let updated = fs.stat(file.inode), updated.generation == t.generation else {
                SMP.metadata { unsafe readWrite = false }
                return .error(5)
            }
            SMP.metadata {
                let parent = unsafe entries[t.index - first].file!.parent
                unsafe entries[t.index - first].file = metadata(updated, parent)
            }
            return .value(UInt64(t.count))
        }
    }

    // Only committed blocks and already published log records are immutable.
    // Never cache tail validation, read-back verification or log rotation.
    private static func readPublished(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        #if ZFS_ROTATION_TESTS
        VirtioBlock.independentRead(sector, into: &bytes)
        #else
        unsafe RootPartition(sectors: BootIdentity.sectors, independent: true).read(sector, into: &bytes)
        #endif
    }

    // OpenZFS readers need independent mutable node caches but may share
    // a frozen replay index. No pool append, rotation or index reclamation
    // can occur during the read grant. Never retain a path into the registry.
    @inline(never)
    private static func withTransferPath<T>(_ t: Transfer, _ body: (Span<UInt8>) -> T?) -> T? {
        var storage = InlineArray<1024, UInt8>(repeating: 0)
        guard let length = SMP.metadata({
            path(t.index) { name in
                for i in 0..<name.count { storage[i] = name[i] }
                return name.count
            }
        }) else { return nil }
        let name = storage.span.extracting(0..<length)
        return body(name)
    }

    private static func readZFS(_ t: Transfer, vm: Int, address: UInt64) -> ResultCode? {
        withTransferPath(t) { name in
            return volume.read {
                guard var view = unsafe pool,
                      let file = view.info(name, read: readPublished),
                      file.object + (1 << 48) == t.number, file.size == t.size else { return .error(5) }
                var count: Int?
                guard UserSpace.residentOutput(vm, address, t.count, { bytes in
                    SMP.started(.fileRead)
                    count = view.read(file, offset: t.offset, into: &bytes, read: readPublished)
                    SMP.finished(.fileRead)
                }) else { return nil }
                guard let count else { return .error(5) }
                return .value(UInt64(count))
            }
        }
    }

    private static func writeZFS(_ t: Transfer, bytes: Span<UInt8>, deferred: Bool) -> ResultCode? {
        withTransferPath(t) { name in
            volume.write {
                if !deferred {
                    let needed = 1 + (bytes.count - 1) / ZFS.maxWriteSize
                    guard unsafe pool?.reserveWrites(reserve + needed) == true else { return nil }
                }
                return commitZFS(t, name: name, bytes: bytes)
            }
        }
    }

    private static func commitZFS(_ t: Transfer, name: Span<UInt8>, bytes: Span<UInt8>) -> ResultCode? {
        guard SMP.metadata({ unsafe readWrite }),
              let file = unsafe pool?.info(name, read: readPublished),
              file.object + (1 << 48) == t.number, file.size == t.size else { return .error(5) }
        let count = unsafe pool?.writeSome(file, offset: t.offset, from: bytes,
            read: VirtioBlock.independentRead, write: VirtioBlock.independentWrite,
            flush: VirtioBlock.independentFlush)
        guard let count else { return .error(5) }
        guard let updated = unsafe pool?.info(name, read: readPublished),
              updated.object == file.object else {
            SMP.metadata { unsafe readWrite = false }
            return .error(5)
        }
        SMP.metadata {
            let parent = unsafe entries[t.index - first].file!.parent
            unsafe entries[t.index - first].file = metadata(updated, parent)
        }
        return .value(UInt64(count))
    }

    // All participants hold a shared directory grant and their own inode.
    // A follower lends only its staged DMA buffer and unused descriptor
    // chain. It polls a generation without joining the metadata ticket
    // queue, so a preempted poller cannot stall the whole transaction.
    private static let batch = SMP.Ticket()
    private static let committed = SMP.Epoch()
    nonisolated(unsafe) private static var offers = Root.Overwrites(repeating: nil)
    nonisolated(unsafe) private static var results = InlineArray<4, Root.SectorPairResult?>(repeating: nil)
    nonisolated(unsafe) private static var coordinating = false
    nonisolated(unsafe) private static var poisoned = false

    private static func overwrite(_ fs: Root, _ cpu: Int, _ request: Root.Overwrite,
                                  _ data: Span<UInt8>) -> Root.SectorPairResult {
        VirtioBlock.stage(cpu, data)
        batch {
            unsafe offers[cpu] = request
            unsafe results[cpu] = nil
        }
        while true {
            let observed = committed.current
            var leader = false
            let result: Root.SectorPairResult? = batch {
                if let ready = unsafe results[cpu] { return ready }
                if unsafe poisoned {
                    unsafe offers[cpu] = nil
                    return .failed
                }
                if unsafe !coordinating {
                    unsafe coordinating = true
                    leader = true
                }
                return nil
            }
            if let result { return result }
            if leader { break }
            while committed.current == observed { smp_relax() }
        }
        var members = Root.Sectors(repeating: 0)
        var counts = InlineArray<4, Int>(repeating: 0)
        let result = fs.overwriteBatch(leader: cpu, first: request, now: now, gather: {
            let waiting = batch { unsafe offers }
            for i in 0..<4 { counts[i] = Int(waiting[i]?.count ?? 0) }
            return waiting
        }, transfer: { sectors in
            members = sectors
            return RootPartition.writeGroup(sectors, counts)
        })
        if result == .failed { SMP.metadata { unsafe readWrite = false } }
        batch {
            if result == .failed { unsafe poisoned = true }
            for i in 0..<4 where members[i] != 0 || i == cpu {
                unsafe offers[i] = nil
                unsafe results[i] = result
            }
            unsafe coordinating = false
            committed.advance()
        }
        return result
    }
    #endif

    enum PairedSectorResult { case unavailable, committed, failed }

    // Only the BSP calls this from a two-member lio_listio service. A
    // mapped file needs PosixSHM.wroteNative propagation, so use the ordinary
    // path for it. The UFS plan itself decides whether two extents are
    // independent; no registry or cache change occurs when unavailable.
    static func writeExistingSectorPair(_ left: Int, at leftOffset: UInt64,
                                        from leftBytes: Span<UInt8>, _ right: Int,
                                        at rightOffset: UInt64, from rightBytes: Span<UInt8>)
        -> PairedSectorResult {
        guard left != right, let fs = unsafe ufs,
              editable(left, directory: false), editable(right, directory: false),
              let leftInfo = stat(left), let rightInfo = stat(right),
              let leftFile = inode(left, on: fs), let rightFile = inode(right, on: fs)
        else { return .unavailable }
        #if !XFCE
        // A replaced but still open inode can live in a retired registry
        // slot. Keep its close/write lifecycle on the existing scalar path.
        guard !retired(left), !retired(right) else { return .unavailable }
        #endif
        #if hasFeature(Embedded)
        guard !PosixSHM.access({ $0.hasNative(leftInfo.inode) || $0.hasNative(rightInfo.inode) })
        else { return .unavailable }
        #else
        _ = leftInfo
        _ = rightInfo
        #endif
        let result = fs.writeExistingSectorPair(leftFile, offset: leftOffset, from: leftBytes,
                                                 rightFile, offset: rightOffset,
                                                 from: rightBytes, now: now)
        switch result {
        case .unavailable: return .unavailable
        case .failed:
            unsafe readWrite = false
            return .failed
        case .committed:
            guard refreshPayload(left), refreshPayload(right) else {
                unsafe readWrite = false
                return .failed
            }
            #if UFS_PAIR_TESTS
            Console.write("UFS paired sector write committed\n")
            #endif
            return .committed
        }
    }

    static func writeDisk(_ i: Int, offset: UInt64, from bytes: Span<UInt8>) -> Int? {
        guard editable(i, directory: false) else { return nil }
        let count: Int
        if let fs = unsafe ufs {
            guard let file = inode(i, on: fs),
                  let n = fs.write(file, offset: offset, from: bytes, now: now) else { return nil }
            count = n
        } else {
            guard let file = path(i, { name in unsafe pool?.info(name, read: readStable) }) ?? nil,
                  let n = unsafe pool?.writeSome(file, offset: offset, from: bytes,
                                               read: VirtioBlock.readRoot, write: VirtioBlock.writeRoot,
                                               flush: VirtioBlock.flushRoot,
                                               aliasesVerified: file.links > 1 && stat(i)?.links == file.links) else { return nil }
            count = n
        }
        return refreshPayload(i) ? count : nil
    }

    static func truncate(_ i: Int, size: UInt64) -> Bool {
        guard editable(i, directory: false), size <= Int.max else { return false }
        #if hasFeature(Embedded)
        if let info = stat(i), size < info.size, PosixSHM.access({ $0.hasNative(info.inode) }) { return false }
        #endif
        if let fs = unsafe ufs {
            guard let file = inode(i, on: fs),
                  fs.truncate(file, size: size, now: now) else { return false }
        } else {
            guard let file = path(i, { name in unsafe pool?.info(name, read: readStable) }) ?? nil,
                  unsafe pool?.truncate(file, size: size, read: VirtioBlock.readRoot, write: VirtioBlock.writeRoot,
                                       flush: VirtioBlock.flushRoot,
                                       aliasesVerified: file.links > 1 && stat(i)?.links == file.links) == true else { return false }
        }
        return refreshPayload(i)
    }

    private static func refreshPayload(_ i: Int) -> Bool {
        guard let info = stat(i) else { return false }
        return info.links > 1 ? refreshAliases(info.inode) : refresh(i)
    }
}

#if !XFCE
// The EFI loader reads the original /etc files into fixed-size slots.
// Keep those originals bootable. Each pw(8) rename commits one replacement
// to a private directory on the same filesystem as its temporary file.
extension NativeFiles {
    private static let accountDirectory = ".swiftbsd-pw"
    private nonisolated(unsafe) static var etc = -1
    private nonisolated(unsafe) static var overrides = -1

    static func privateAccounts(_ parent: Int, _ name: Span<UInt8>) -> Bool {
        unsafe parent == etc && name.equals(accountDirectory)
    }

    // Enumerate once, before login. A failed read or bad metadata must
    // never look like a missing override and restore the factory password.
    private static func loadAccounts() -> Bool {
        guard let parent = BaseImage.lookup(BaseImage.root, "etc".utf8Span.span) else { return false }
        unsafe etc = parent
        var storage: Int?
        var valid = true
        guard visit(parent, { name, index in
            if name.equals(accountDirectory) {
                if storage != nil { valid = false; return false }
                storage = index
            }
            return true
        }), valid else { return false }
        guard let storage else { return true }
        guard let meta = stat(storage), meta.mode == 0o040700, meta.uid == 0, meta.gid == 0,
              visit(storage, { name, id in
                  guard let kind = AccountFile(name, temporary: false),
                        let info = stat(id), validAccount(info, kind),
                        BaseImage.lookup(parent, name) != nil else { valid = false; return false }
                  return true
              }), valid else { return false }
        unsafe overrides = storage
        return true
    }

    private static func accountStorage() -> Int? {
        if unsafe overrides >= 0 { return unsafe overrides }
        guard let dir = unsafe create(etc, accountDirectory.utf8Span.span, mode: 0o700,
                                      uid: 0, gid: 0, folder: true) else { return nil }
        unsafe overrides = dir
        return dir
    }

    private static func validAccount(_ info: BaseImage.Metadata, _ type: AccountFile) -> Bool {
        info.links == 1 && info.mode & 0o170000 == 0o100000 &&
            type.accepts(FilePermissions(uid: info.uid, gid: info.gid, mode: info.mode & 0o7777))
    }

    static func accountOverride(_ parent: Int, _ name: Span<UInt8>) -> Int? {
        guard unsafe parent == etc && overrides >= 0 else { return nil }
        return unsafe find(overrides, name)
    }

    static func accountTarget(_ index: Int) -> AccountFile? {
        guard let info = BaseImage.stat(index) else { return nil }
        if owns(index) {
            guard unsafe info.parent == overrides, let leaf = name(index) else { return nil }
            return AccountFile(leaf.bytes.span.extracting(0..<leaf.count), temporary: false)
        }
        guard unsafe info.parent == etc else { return nil }
        return BaseImage.path(index) { AccountFile($0.extracting(5...), temporary: false) } ?? nil
    }

    // Only unlinked versions with live open descriptions need private
    // pages. A slot cannot outlive the last descriptor for that version.
    private struct OldAccount {
        var pages = UserSpace.SharedPages()
        var occupied = false
    }
    private nonisolated(unsafe) static var oldAccounts = OpenFileSlots<OldAccount>(repeating: OldAccount())

    private static func saveAccount(_ index: Int, size: Int) -> Int? {
        var slot = 0
        while unsafe slot < oldAccounts.count && oldAccounts[slot].occupied { slot += 1 }
        guard unsafe slot < oldAccounts.count && oldAccounts[slot].pages.resize((size + 4095) / 4096)
        else { return nil }
        var page = InlineArray<4096, UInt8>(repeating: 0)
        var offset = 0
        while offset < size {
            let n = min(size - offset, page.count)
            var part = page.mutableSpan._consumingExtracting(0..<n)
            guard read(index, offset: UInt64(offset), into: &part) == n,
                  unsafe oldAccounts[slot].pages.writeChunk(at: offset, bytes: part.span) else {
                unsafe oldAccounts[slot].pages.destroy()
                return nil
            }
            offset += n
        }
        unsafe oldAccounts[slot].occupied = true
        return slot
    }

    static func retired(_ index: Int) -> Bool {
        unsafe owns(index) && entries[index - first].retired != nil
    }

    static func closeRetired(_ index: Int) {
        guard owns(index), let slot = unsafe entries[index - first].retired else { return }
        unsafe oldAccounts[slot].pages.destroy()
        unsafe oldAccounts[slot].occupied = false
        unsafe entries[index - first] = Entry(next: free)
        unsafe free = index
    }

    private static func readRetired(_ slot: Int, offset: UInt64, into bytes: inout MutableSpan<UInt8>) -> Int? {
        var done = 0
        while done < bytes.count {
            guard let n = unsafe oldAccounts[slot].pages.withChunk(at: Int(offset) + done,
                count: bytes.count - done, { input in
                    for j in 0..<input.count { bytes[done + j] = input[j] }
                    return input.count
                }) else { return nil }
            done += n
        }
        return done
    }

    static func publishAccount(_ source: Int, replacing target: Int, account: AccountFile, keepOld: Bool) -> ResultCode {
        if pinned(source) { return .error(16) }
        guard let input = stat(source), unsafe input.parent == etc,
              let old = name(source), validAccount(input, account),
              AccountFile(old.bytes.span.extracting(0..<old.count), temporary: true) == account,
              let info = BaseImage.stat(target), validAccount(info, account),
              let leaf = name(target) ?? (BaseImage.path(target) { TemporaryFile.Name($0.extracting(5...)) }),
              let storage = accountStorage() else { return .error(30) }
        let prior = owns(target) ? target : nil
        guard lookup(storage, leaf.bytes.span.extracting(0..<leaf.count)) == prior else { return .error(5) }
        var saved: Int?
        if keepOld {
            guard let slot = saveAccount(target, size: Int(info.size)) else { return .error(12) }
            saved = slot
        }
        guard rename(source, to: leaf, replacing: prior, into: storage, retainTarget: saved != nil) else {
            if let saved {
                unsafe oldAccounts[saved].pages.destroy()
                unsafe oldAccounts[saved].occupied = false
            }
            return .error(5)
        }
        if let saved {
            unsafe entries[target - first].retired = saved
            unsafe entries[target - first].file = .init(mode: info.mode, uid: info.uid, gid: info.gid,
                size: info.size, inode: info.inode, links: 0, mtime: info.mtime, parent: storage,
                allocatedBlocks: info.allocatedBlocks, atime: info.atime, atimeNanos: info.atimeNanos,
                mtimeNanos: info.mtimeNanos)
        }
        return .value(0)
    }
}
#endif

#endif
