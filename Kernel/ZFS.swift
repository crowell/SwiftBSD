// Single-disk FreeBSD boot filesystem. The caller must provide exclusive,
// stable media and partition-relative I/O. No symlink or dataset crossing.
// Unsupported formats, invalid metadata and I/O failures return nil.
struct ZFSIdentity: Equatable {
    let poolGUID, vdevGUID, bootDataset, txg: UInt64
    let rootChecksum0, rootChecksum1, rootChecksum2, rootChecksum3: UInt64

    static func == (a: Self, b: Self) -> Bool {
        // Avoid a compiler-emitted memcmp on freestanding targets.
        var changed = (a.poolGUID ^ b.poolGUID) | (a.vdevGUID ^ b.vdevGUID)
        changed |= (a.txg ^ b.txg) | (a.bootDataset ^ b.bootDataset)
        changed |= (a.rootChecksum0 ^ b.rootChecksum0) | (a.rootChecksum1 ^ b.rootChecksum1)
        changed |= (a.rootChecksum2 ^ b.rootChecksum2) | (a.rootChecksum3 ^ b.rootChecksum3)
        return changed == 0
    }
}

struct ZFSFile {
    let object, size, mode, uid, gid, mtime: UInt64
    fileprivate let generation: UInt64
    fileprivate let identity: ZFSIdentity
}

struct ZFS {
    let identity: ZFSIdentity
    private var intent: ZFSIntent
    var writable: Bool { intent.writable }
    private let rootID: UInt64
    private var cache: ZFSCache
    private let disk: ZFSVdev
    private let meta: ZFSNode
    private let root: ZFSNode
    private let layouts: ZFSNode
    private let modeID: UInt16
    private let sizeID: UInt16
    var txg: UInt64 { disk.txg }
    var poolGUID: UInt64 { disk.poolGUID }

    // DMU_POOL_DIRECTORY_OBJECT -> pool_props -> bootfs. Boot environments
    // can be many datasets below the root. bootfs already names the exact
    // DSL dataset object in the MOS, independent of its mountpoint.
    private static func bootDataset(_ mos: ZFSNode, on disk: ZFSVdev, cache: inout ZFSCache, read: ZFSRead) -> UInt64? {
        guard let dir = mos.object(1, on: disk, cache: &cache, read: read), dir.type == 1,
              let properties = dir.zap("pool_props".utf8Span.span, on: disk, cache: &cache, read: read),
              properties.count == 0 else { return nil }
        if let id = properties.scalar {
            guard let props = mos.object(id, on: disk, cache: &cache, read: read),
                  let boot = props.zap("bootfs".utf8Span.span, on: disk, cache: &cache, read: read),
                  boot.count == 0 else { return nil }
            if let selected = boot.scalar, selected != 0 { return selected }
        }
        guard let id = dir.value("root_dataset", on: disk, cache: &cache, read: read),
              let dsl = mos.object(id, on: disk, cache: &cache, read: read),
              dsl.raw[4] == 12, dsl.bonusSize >= 16 else { return nil }
        return dsl.raw.span.zfs64(dsl.bonus + 8)
    }

    static func open(sectors: UInt64, read: ZFSRead) -> Self? {
        var cache = ZFSCache()
        guard let disk = ZFSVdev.select(sectors: sectors, read: read), let pointer = disk.root,
              let mos = ZFSNode.objectSet(pointer, kind: 1, on: disk, read: read),
              let id = bootDataset(mos, on: disk, cache: &cache, read: read),
              let dataset = mos.object(id, on: disk, cache: &cache, read: read),
              dataset.raw[4] == 16, dataset.bonusSize >= 256 else { return nil }
        let ds = ZFSPointer(dataset.raw.span, dataset.bonus + 128)
        guard let meta = ZFSNode.objectSet(ds, kind: 2, on: disk, read: read),
              let master = meta.object(1, on: disk, cache: &cache, read: read), master.type == 21,
              let rootID = master.value("ROOT", on: disk, cache: &cache, read: read),
              let root = meta.object(rootID, on: disk, cache: &cache, read: read), root.type == 20,
              let saID = master.value("SA_ATTRS", on: disk, cache: &cache, read: read),
              let attrs = meta.object(saID, on: disk, cache: &cache, read: read), attrs.type == 45,
              let registryID = attrs.value("REGISTRY", on: disk, cache: &cache, read: read),
              let registry = meta.object(registryID, on: disk, cache: &cache, read: read), registry.type == 46,
              let mode = registry.value("ZPL_MODE", on: disk, cache: &cache, read: read), mode >> 16 == 8 << 8,
              let size = registry.value("ZPL_SIZE", on: disk, cache: &cache, read: read), size >> 16 == 8 << 8,
              let layoutID = attrs.value("LAYOUTS", on: disk, cache: &cache, read: read),
              let layouts = meta.object(layoutID, on: disk, cache: &cache, read: read), layouts.type == 47
            else { return nil }
        let identity = ZFSIdentity(poolGUID: disk.poolGUID, vdevGUID: disk.diskGUID,
                                   bootDataset: id, txg: disk.txg,
                                   rootChecksum0: pointer.raw.span.zfs64(96), rootChecksum1: pointer.raw.span.zfs64(104),
                                   rootChecksum2: pointer.raw.span.zfs64(112), rootChecksum3: pointer.raw.span.zfs64(120))
        var intent = ZFSIntent()
        guard intent.open(ds, dataset: id, mos: mos, on: disk, cache: &cache, read: read) else { return nil }
        return Self(identity: identity, intent: intent, rootID: rootID,
                    cache: cache, disk: disk, meta: meta, root: root, layouts: layouts,
                    modeID: UInt16(truncatingIfNeeded: mode), sizeID: UInt16(truncatingIfNeeded: size))
    }

    // FreeBSD creates regular files with the first two eight-byte system
    // attributes MODE and SIZE. Validate this against the actual layout.
    private mutating func regularInfo(_ node: ZFSNode, object: UInt64, read: ZFSRead) -> ZFSFile? {
        let base = node.bonus
        guard node.type == 19, node.raw[4] == 44, node.bonusSize >= 24,
              node.raw.span.zfs32(base) == 0x2f505a else { return nil }
        let info = node.raw.span.zfs16(base + 4)
        let header = (info >> 10) * 8
        guard header >= 8, header + 88 <= node.bonusSize else { return nil }
        var number = max(1, info & 1023)
        var digits = InlineArray<4, UInt8>(repeating: 0)
        var start = 4
        repeat {
            start -= 1
            digits[start] = UInt8(number % 10) + 48
            number /= 10
        } while number != 0
        guard let layout = layouts.zap(digits.span.extracting(start..<4), on: disk, cache: &cache, read: read),
              layout.count >= 9, layout.attributes[0] == modeID, layout.attributes[1] == sizeID,
              layout.attributes[2] == 4, layout.attributes[3] == 12, layout.attributes[4] == 13,
              layout.attributes[5] == 7, layout.attributes[6] == 11,
              layout.attributes[7] == 0, layout.attributes[8] == 1,
              node.raw.span.zfs64(base + header) & 0xf000 == 0x8000 else { return nil }
        let fields = base + header
        return ZFSFile(object: object, size: node.raw.span.zfs64(fields + 8), mode: node.raw.span.zfs64(fields),
                       uid: node.raw.span.zfs64(fields + 24), gid: node.raw.span.zfs64(fields + 32),
                       mtime: node.raw.span.zfs64(fields + 72), generation: node.raw.span.zfs64(fields + 16),
                       identity: identity)
    }

    private func validName(_ name: Span<UInt8>) -> Bool {
        guard !name.isEmpty, name.count <= 255, !name.zfsEquals(".".utf8Span.span),
              !name.zfsEquals("..".utf8Span.span) else { return false }
        for i in 0..<name.count where name[i] == 0 || name[i] == 47 { return false }
        return true
    }

    private mutating func directory(_ path: Span<UInt8>, read: ZFSRead) -> (ZFSNode, UInt64)? {
        guard path.count > 0, path.count < 1024, path[0] == 47 else { return nil }
        if path.count == 1 { return (root, rootID) }
        var node = root, start = 1, object = rootID
        for i in 1...path.count {
            if i < path.count && path[i] != 47 { continue }
            let name = path.extracting(start..<i)
            guard validName(name),
                  let value = node.zap(name, on: disk, cache: &cache, read: read)?.scalar,
                  let next = meta.object(value & 0xffff_ffff_ffff, on: disk, cache: &cache, read: read),
                  next.type == 20 else { return nil }
            object = value & 0xffff_ffff_ffff
            node = next
            start = i + 1
        }
        return (node, object)
    }

    private mutating func entry(_ path: Span<UInt8>, read: ZFSRead) -> (UInt64, Int, ZFSValue)? {
        guard path.count >= 2, path.count < 1024, path[0] == 47 else { return nil }
        var slash = path.count - 1
        while path[slash] != 47 { slash -= 1 }
        let name = path.extracting((slash + 1)..<path.count)
        guard validName(name),
              let (dir, parent) = directory(path.extracting(0..<max(1, slash)), read: read),
              let value = dir.zap(name, on: disk, cache: &cache, read: read),
              value.count == 0 else { return nil }
        return (parent, slash + 1, value)
    }

    private func created(_ object: UInt64, _ attrs: ZFSIntent.Creation) -> ZFSFile {
        ZFSFile(object: object, size: intent.size(object, base: 0), mode: attrs.mode,
                uid: attrs.uid, gid: attrs.gid, mtime: attrs.time, generation: txg + 1, identity: identity)
    }

    mutating func visitCreated(in path: Span<UInt8>, read: ZFSRead,
                               _ visit: (Span<UInt8>, ZFSFile) -> Bool) -> Bool {
        guard let (_, parent) = directory(path, read: read) else { return false }
        return intent.visit(parent, read: read) { name, object, attrs in
            visit(name, created(object, attrs))
        }
    }

    mutating func info(_ path: Span<UInt8>, read: ZFSRead) -> ZFSFile? {
        guard let (parent, index, value) = entry(path, read: read) else { return nil }
        if let id = value.scalar {
            let object = id & 0xffff_ffff_ffff
            guard let node = meta.object(object, on: disk, cache: &cache, read: read),
                  let file = regularInfo(node, object: object, read: read) else { return nil }
            return ZFSFile(object: object, size: intent.size(object, base: file.size), mode: file.mode,
                           uid: file.uid, gid: file.gid, mtime: file.mtime,
                           generation: file.generation, identity: identity)
        }
        var result: ZFSFile?
        guard intent.visit(parent, read: read, { name, object, attrs in
            if !name.zfsEquals(path.extracting(index..<path.count)) { return true }
            result = created(object, attrs)
            return false
        }) else { return nil }
        return result
    }

    // Reserve one unallocated fixed-size slot in an existing dnode block.
    // Skip blocks with multi-slot dnodes. TX_CREATE claims this exact slot
    // at import. Never extend or edit a committed dnode block here.
    private mutating func unusedObject(read: ZFSRead) -> UInt64? {
        guard meta.blockSize > 0, meta.blockSize <= 131072, meta.lastBlock < 1 << 40 else { return nil }
        let slots = meta.blockSize / 512
        var block = ZFSBuffer(repeating: 0)
        for i in 0...min(127, meta.lastBlock) {
            let id = meta.lastBlock - i
            guard meta.load(id, on: disk, into: &block, cache: &cache, read: read) else { continue }
            var single = true
            for slot in 0..<slots where block[slot * 512 + 12] != 0 { single = false }
            if !single { continue }
            for slot in 0..<slots where block[slot * 512] == 0 {
                let object = id * UInt64(slots) + UInt64(slot)
                if object > 1 && !intent.created(object) &&
                   block.span.extracting((slot * 512)..<(slot * 512 + 512)).zfsZero { return object }
            }
        }
        return nil
    }

    mutating func create(_ path: Span<UInt8>, mode: UInt64, uid: UInt64, gid: UInt64, read: ZFSRead,
                         write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> ZFSFile? {
        guard writable, (mode & ~0o100777) == 0, uid < UInt32.max, gid < UInt32.max,
              let (parent, index, value) = entry(path, read: read), value.scalar == nil else { return nil }
        let name = path.extracting(index..<path.count)
        for i in 0..<name.count where name[i] >= 128 { return nil }
        var exists = false
        guard intent.visit(parent, read: read, { other, _, _ in
            exists = name.zfsEquals(other)
            return !exists
        }), !exists, let object = unusedObject(read: read) else { return nil }
        let attrs = ZFSIntent.Creation(mode: mode | 0o100000, uid: uid, gid: gid, time: disk.timestamp)
        guard intent.append(object, at: parent, bytes: name, create: attrs, read: read, write: write,
                            flush: flush) else { return nil }
        return created(object, attrs)
    }

    mutating func read(_ file: ZFSFile, offset: UInt64, into bytes: inout MutableSpan<UInt8>, read: ZFSRead) -> Int? {
        guard file.identity == identity else { return nil }
        var copied = 0, base: UInt64 = 0
        if !intent.created(file.object) {
            guard let node = meta.object(file.object, on: disk, cache: &cache, read: read),
                  let current = regularInfo(node, object: file.object, read: read),
                  current.generation == file.generation else { return nil }
            base = current.size
            let length = intent.size(file.object, base: base)
            if offset >= length { return 0 }
            guard let n = copy(node, size: min(length, base), offset: offset, into: &bytes, read: read)
                else { return nil }
            copied = n
        } else if file.generation != txg + 1 { return nil }
        let length = intent.size(file.object, base: base)
        if offset >= length { return 0 }
        let count = Int(min(length - offset, UInt64(bytes.count)))
        for i in copied..<count { bytes[i] = 0 }
        guard intent.overlay(file.object, offset: offset, count: count, into: &bytes, read: read) else { return nil }
        return count
    }

    private mutating func current(_ file: ZFSFile, read: ZFSRead) -> Bool {
        guard file.identity == identity, writable else { return false }
        if intent.created(file.object) { return file.generation == txg + 1 }
        guard let node = meta.object(file.object, on: disk, cache: &cache, read: read),
              let attrs = regularInfo(node, object: file.object, read: read) else { return false }
        return file.generation == attrs.generation
    }

    mutating func write(_ file: ZFSFile, offset: UInt64, from bytes: Span<UInt8>, read: ZFSRead,
                        write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard current(file, read: read) else { return false }
        if bytes.isEmpty { return true }
        return intent.append(file.object, at: offset, bytes: bytes, read: read, write: write, flush: flush)
    }

    mutating func truncate(_ file: ZFSFile, size: UInt64, read: ZFSRead,
                           write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard current(file, read: read) else { return false }
        return intent.append(file.object, at: size, bytes: Span(), read: read, write: write, flush: flush)
    }

    func fileSize(_ path: Span<UInt8>, read: ZFSRead) -> UInt64? {
        var view = self
        return view.info(path, read: read)?.size
    }

    // Returns the byte count, including zero at EOF. Discard the complete
    // output on failure, as earlier verified records may have been copied.
    func read(_ path: Span<UInt8>, offset: UInt64, into bytes: inout MutableSpan<UInt8>, read: ZFSRead) -> Int? {
        var view = self
        guard let file = view.info(path, read: read) else { return nil }
        return view.read(file, offset: offset, into: &bytes, read: read)
    }

    // Validate the boot manifest's file size before copying any bytes.
    // Retain verified metadata across successive loads from the same pool.
    mutating func readExact(_ path: Span<UInt8>, into bytes: inout MutableSpan<UInt8>, read: ZFSRead) -> Bool {
        guard let file = info(path, read: read), file.size == UInt64(bytes.count) else { return false }
        return self.read(file, offset: 0, into: &bytes, read: read) == Int(file.size)
    }

    private mutating func copy(_ node: ZFSNode, size: UInt64, offset: UInt64,
                               into bytes: inout MutableSpan<UInt8>, read: ZFSRead) -> Int? {
        if offset >= size { return 0 }
        guard node.blockSize > 0 else { return nil }
        let count = Int(min(size - offset, UInt64(bytes.count)))
        let stride = UInt64(node.blockSize)
        var block = ZFSBuffer(repeating: 0)
        var done = 0
        while done < count {
            let pos = offset + UInt64(done)
            let begin = Int(pos % stride)
            let n = min(count - done, node.blockSize - begin)
            guard node.load(pos / stride, on: disk, into: &block, cache: &cache, read: read) else { return nil }
            for i in 0..<n { bytes[done + i] = block[begin + i] }
            done += n
        }
        return count
    }
}
