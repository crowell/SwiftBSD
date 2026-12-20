#if NATIVE_ROOT || !hasFeature(Embedded)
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
    let object, size: UInt64
    fileprivate(set) var mode, uid, gid: UInt64
    let links: UInt64
    fileprivate(set) var atime, atimeNanos, mtime, mtimeNanos: UInt64
    fileprivate(set) var allocatedBlocks: UInt64?
    var regular: Bool { mode & 0o170000 == 0o100000 }
    var directory: Bool { mode & 0o170000 == 0o040000 }
    var symlink: Bool { mode & 0o170000 == 0o120000 }
    fileprivate var linkOffset = 0
    // FreeBSD OpenZFS ZFS_READONLY, IMMUTABLE, NOUNLINK and APPENDONLY.
    // The bounded writer conservatively refuses mutations of flagged nodes.
    fileprivate var flags: UInt64 = 0
    fileprivate var editable: Bool { flags & 0x71_0000_0000 == 0 }
    fileprivate let generation: UInt64
    fileprivate let identity: ZFSIdentity
}

struct ZFS {
    let identity: ZFSIdentity
    private var intent: ZFSIntent
    #if ZFS_ROTATION_TESTS
    mutating func rotateLog(read: ZFSRead, write: (UInt64, Span<UInt8>) -> Bool,
                            flush: () -> Bool, replaceHead: (UInt64, Span<UInt8>) -> Bool) -> Bool {
        parentCache = DirectoryCache()
        return intent.rotate(on: disk, read: read, write: write, flush: flush, replaceHead: replaceHead)
    }
    #endif
    var writable: Bool { intent.writable }
    private let rootID: UInt64
    private let committedBytes: UInt64
    var totalBytes: UInt64 {
        // OpenZFS allocates only whole metaslabs of this device.
        guard (24...34).contains(disk.msShift) else { return disk.allocationSectors * 512 }
        return ((disk.allocationSectors * 512) >> disk.msShift) << disk.msShift
    }
    var usedBytes: UInt64 {
        let used = min(totalBytes, committedBytes)
        return used + min(totalBytes - used, intent.reservedBytes)
    }
    var remainingTransactions: Int { intent.remaining }
    mutating func reserveWrites(_ n: Int) -> Bool { intent.reserveWrites(n) }
    var pendingTransactions: Int { intent.count }
    var transactionCapacity: Int { intent.capacity }
    static let maxWriteSize = 8192 - 376
    private var cache: ZFSCache
    private struct DirectoryCache {
        var path = InlineArray<1024, UInt8>(repeating: 0)
        var length = 0
        var value: (ZFSNode?, UInt64)?
    }
    private var parentCache = DirectoryCache()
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

    static func open(sectors: UInt64, runtime: Bool = false, validationRead: ZFSValidationRead? = nil,
                     read: ZFSRead) -> Self? {
        var cache = ZFSCache()
        guard var disk = ZFSVdev.select(sectors: sectors, read: read), let pointer = disk.root,
              let mos = ZFSNode.objectSet(pointer, kind: 1, on: disk, read: read),
              let id = bootDataset(mos, on: disk, cache: &cache, read: read),
              let dataset = mos.object(id, on: disk, cache: &cache, read: read),
              dataset.raw[4] == 16, dataset.bonusSize >= 256 else { return nil }
        let ds = ZFSPointer(dataset.raw.span, dataset.bonus + 128)
        guard let meta = ZFSNode.objectSet(ds, kind: 2, on: disk, read: read),
              let master = meta.object(1, on: disk, cache: &cache, read: read), master.type == 21,
              // ZAP and pending log entries are compared byte for byte.
              // OpenZFS defaults missing ZPL properties to case-sensitive,
              // unnormalized names. A failed property read is an error.
              let normalization = master.zap("normalization".utf8Span.span, on: disk, cache: &cache, read: read),
              normalization.count == 0, (normalization.scalar ?? 0) == 0,
              let sensitivity = master.zap("casesensitivity".utf8Span.span, on: disk, cache: &cache, read: read),
              sensitivity.count == 0, (sensitivity.scalar ?? 0) == 0,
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
        guard let poolRoot = mos.object(1, on: disk, cache: &cache, read: read),
              let rootDS = poolRoot.value("root_dataset", on: disk, cache: &cache, read: read),
              let dsl = mos.object(rootDS, on: disk, cache: &cache, read: read),
              dsl.raw[4] == 12, dsl.bonusSize >= 48 else { return nil }
        let used = dsl.raw.span.zfs64(dsl.bonus + 40)
        disk.validationRead = validationRead
        var intent = ZFSIntent()
        guard intent.open(ds, dataset: id, mos: mos, meta: meta, used: used, runtime: runtime,
                          on: disk, cache: &cache, read: read) else {
            intent.discard()
            return nil
        }
        return Self(identity: identity, intent: intent, rootID: rootID, committedBytes: used,
                    cache: cache, disk: disk, meta: meta, root: root, layouts: layouts,
                    modeID: UInt16(truncatingIfNeeded: mode), sizeID: UInt16(truncatingIfNeeded: size))
    }

    private mutating func saLayout(_ info: Int, read: ZFSRead) -> ZFSValue? {
        var number = max(1, info & 1023)
        var digits = InlineArray<4, UInt8>(repeating: 0)
        var start = 4
        repeat {
            start -= 1
            digits[start] = UInt8(number % 10) + 48
            number /= 10
        } while number != 0
        return layouts.zap(digits.span.extracting(start..<4), on: disk, cache: &cache, read: read)
    }

    // Validate the FreeBSD SA layout before using fixed field offsets.
    private mutating func attributes(_ node: ZFSNode, object: UInt64, read: ZFSRead) -> ZFSFile? {
        let base = node.bonus
        guard node.type == 19 || node.type == 20, node.raw[4] == 44, node.bonusSize >= 24,
              node.raw.span.zfs32(base) == 0x2f505a else { return nil }
        let info = node.raw.span.zfs16(base + 4)
        let header = (info >> 10) * 8
        guard header >= 8, header + 128 <= node.bonusSize else { return nil }
        guard let layout = saLayout(info, read: read),
              layout.count >= 12, layout.attributes[0] == modeID, layout.attributes[1] == sizeID,
              layout.attributes[2] == 4, layout.attributes[3] == 12, layout.attributes[4] == 13,
              layout.attributes[5] == 7, layout.attributes[6] == 11,
              layout.attributes[7] == 0, layout.attributes[8] == 1,
              layout.attributes[9] == 2, layout.attributes[10] == 3, layout.attributes[11] == 8
            else { return nil }
        let fields = base + header
        var file = ZFSFile(object: object, size: node.raw.span.zfs64(fields + 8), mode: node.raw.span.zfs64(fields),
                           uid: node.raw.span.zfs64(fields + 24), gid: node.raw.span.zfs64(fields + 32),
                           links: node.raw.span.zfs64(fields + 120),
                           atime: node.raw.span.zfs64(fields + 56), atimeNanos: node.raw.span.zfs64(fields + 64),
                           mtime: node.raw.span.zfs64(fields + 72), mtimeNanos: node.raw.span.zfs64(fields + 80),
                           generation: node.raw.span.zfs64(fields + 16), identity: identity)
        guard file.atimeNanos < 1_000_000_000, file.mtimeNanos < 1_000_000_000 else { return nil }
        file.flags = node.raw.span.zfs64(fields + 48)
        guard file.directory ? node.type == 20 : node.type == 19 else { return nil }
        // Inline symlink targets after an optional project ID and ACL.
        // A long target may instead occupy the SA spill block.
        if file.symlink, header >= 16 {
            let i = layout.attributes[12] == 21 ? 13 : 12
            let acl = node.raw.span.zfs16(base + 6)
            let offset = fields + 136 + (i == 13 ? 8 : 0) + ((acl + 7) & ~7)
            if layout.count == i + 3, layout.attributes[i] == 16, layout.attributes[i + 1] == 19,
               layout.attributes[i + 2] == 17, file.size == UInt64(node.raw.span.zfs16(base + 8)),
               offset + Int(file.size) <= base + node.bonusSize { file.linkOffset = offset }
        }
        return file
    }

    private func validName(_ name: Span<UInt8>) -> Bool {
        guard !name.isEmpty, name.count <= 255, !name.zfsEquals(".".utf8Span.span),
              !name.zfsEquals("..".utf8Span.span) else { return false }
        for i in 0..<name.count where name[i] == 0 || name[i] == 47 { return false }
        return true
    }

    private mutating func directory(_ path: Span<UInt8>, read: ZFSRead) -> (ZFSNode?, UInt64)? {
        guard path.count > 0, path.count < 1024, path[0] == 47 else { return nil }
        if path.count == 1 { return (root, rootID) }
        // Cache only positive directory bindings, never attributes or names
        // inside them. Writes to a child leave this path and its immutable
        // committed node intact. Directory unlink and rename invalidate it.
        if parentCache.length == path.count,
           path.zfsEquals(parentCache.path.span.extracting(0..<path.count)) {
            return parentCache.value
        }
        var node: ZFSNode? = root
        var start = 1, object = rootID
        for i in 1...path.count {
            if i < path.count && path[i] != 47 { continue }
            let name = path.extracting(start..<i)
            guard validName(name) else { return nil }
            switch intent.find(object, name: name, read: read) {
            case let .added(id, attrs):
                if let attrs {
                    guard attrs.mode & 0o170000 == 0o040000 else { return nil }
                    node = nil
                } else {
                    guard let moved = meta.object(id, on: disk, cache: &cache, read: read),
                          moved.type == 20 else { return nil }
                    node = moved
                }
                object = id
            case .base:
                guard let value = node?.zap(name, on: disk, cache: &cache, read: read)?.scalar,
                      let next = meta.object(value & 0xffff_ffff_ffff, on: disk, cache: &cache, read: read),
                      next.type == 20 else { return nil }
                object = value & 0xffff_ffff_ffff
                node = next
            default: return nil
            }
            start = i + 1
        }
        for i in 0..<path.count { parentCache.path[i] = path[i] }
        parentCache.length = path.count
        parentCache.value = (node, object)
        return (node, object)
    }

    private mutating func entry(_ path: Span<UInt8>, read: ZFSRead) -> (UInt64, Int, ZFSFile?)? {
        guard path.count >= 2, path.count < 1024, path[0] == 47 else { return nil }
        var slash = path.count - 1
        while path[slash] != 47 { slash -= 1 }
        let name = path.extracting((slash + 1)..<path.count)
        guard validName(name),
              let (dir, parent) = directory(path.extracting(0..<max(1, slash)), read: read) else { return nil }
        switch intent.find(parent, name: name, read: read) {
        case .missing: return (parent, slash + 1, nil)
        case let .added(id, attrs):
            if let attrs { return (parent, slash + 1, created(id, attrs)) }
            guard let file = committed(id, read: read) else { return nil }
            return (parent, slash + 1, file)
        case .base:
            guard let dir else { return (parent, slash + 1, nil) }
            guard let value = dir.zap(name, on: disk, cache: &cache, read: read), value.count == 0
                else { return nil }
            guard let scalar = value.scalar else { return (parent, slash + 1, nil) }
            guard let file = committed(scalar & 0xffff_ffff_ffff, read: read) else { return nil }
            return (parent, slash + 1, file)
        case nil: return nil
        }
    }

    private func adjusted(_ file: ZFSFile) -> ZFSFile {
        let attrs = intent.attributes(file.object)
        var value = file
        if let ownership = attrs.ownership {
            value.mode = (file.mode & 0o170000) | ownership.mode
            value.uid = ownership.uid
            value.gid = ownership.gid
        }
        if let access = attrs.access { (value.atime, value.atimeNanos) = access }
        if let modified = attrs.modified { (value.mtime, value.mtimeNanos) = modified }
        return value
    }

    private func created(_ object: UInt64, _ attrs: ZFSIntent.Creation) -> ZFSFile {
        let size, links: UInt64
        switch attrs.mode & 0o170000 {
        case 0o040000: (size, links) = intent.directoryCounts(object, size: 2, links: 2)
        case 0o120000: (size, links) = (intent.linkSize(object), 1)
        default: (size, links) = (intent.size(object, base: 0), intent.links(object, base: 1))
        }
        return adjusted(ZFSFile(object: object, size: size, mode: attrs.mode, uid: attrs.uid, gid: attrs.gid,
                                links: links, atime: attrs.time, atimeNanos: 0, mtime: attrs.time, mtimeNanos: 0,
                                generation: txg + 1, identity: identity))
    }

    mutating func visitCreated(in path: Span<UInt8>, read: ZFSRead,
                               _ visit: (Span<UInt8>, ZFSFile) -> Bool) -> Bool {
        guard let (_, parent) = directory(path, read: read) else { return false }
        return intent.visit(parent, read: read) { name, object, attrs in
            guard let attrs else { return true }
            return visit(name, created(object, attrs))
        }
    }

    private mutating func committed(_ object: UInt64, read: ZFSRead) -> ZFSFile? {
        guard let node = meta.object(object, on: disk, cache: &cache, read: read),
              let file = attributes(node, object: object, read: read) else { return nil }
        if !file.regular && !file.directory { return file.symlink ? adjusted(file) : file }
        let size, links: UInt64
        var blocks: UInt64?
        if file.directory {
            (size, links) = intent.directoryCounts(object, size: file.size, links: file.links)
        } else {
            // Log writes have no final compressed allocation until replay.
            let pending = intent.sizeOverride(object, base: file.size)
            size = pending ?? file.size
            links = intent.links(object, base: file.links)
            if pending == nil { blocks = node.allocatedBlocks }
        }
        return adjusted(ZFSFile(object: object, size: size, mode: file.mode,
                                uid: file.uid, gid: file.gid, links: links,
                                atime: file.atime, atimeNanos: file.atimeNanos,
                                mtime: file.mtime, mtimeNanos: file.mtimeNanos,
                                allocatedBlocks: blocks, flags: file.flags,
                                generation: file.generation, identity: identity))
    }

    mutating func visit(in path: Span<UInt8>, read: ZFSRead,
                        _ visit: (Span<UInt8>, ZFSFile) -> Bool) -> Bool {
        guard let (directory, parent) = directory(path, read: read) else { return false }
        var more = true, valid = true
        guard directory?.entries(on: disk, read: read, { name, value in
            guard let newer = intent.find(parent, name: name, read: read) else {
                valid = false
                return false
            }
            guard case .base = newer else { return true }
            guard validName(name), let file = committed(value & 0xffff_ffff_ffff, read: read) else {
                valid = false
                return false
            }
            more = visit(name, file)
            return more
        }) != false, valid else { return false }
        if !more { return true }
        let log = intent
        let success = log.visit(parent, read: read) { name, object, attrs in
            if let attrs { return visit(name, created(object, attrs)) }
            guard let file = committed(object, read: read) else {
                valid = false
                return false
            }
            return visit(name, file)
        }
        return success && valid
    }

    mutating func info(_ path: Span<UInt8>, read: ZFSRead) -> ZFSFile? {
        if path.count == 1 && path[0] == 47 { return committed(rootID, read: read) }
        return entry(path, read: read)?.2
    }

    // Allocate object numbers above the last committed dnode block.
    // The log records the object number only. OpenZFS extends the dnode
    // tree via dmu_object_claim on replay. A full last block and multi-slot
    // dnodes in earlier blocks cannot cause collisions.
    private func unusedObject() -> UInt64? {
        guard meta.blockSize > 0, meta.blockSize <= 131072, meta.lastBlock < 1 << 40 else { return nil }
        let first = (meta.lastBlock + 1) * UInt64(meta.blockSize / 512)
        let object = max(first, intent.highestCreated + 1)
        return object > 1 && object < 1 << 48 ? object : nil
    }

    mutating func create(_ path: Span<UInt8>, mode: UInt64, uid: UInt64, gid: UInt64, read: ZFSRead,
                         write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> ZFSFile? {
        add(path, type: 0o100000, mode: mode, uid: uid, gid: gid, read: read, write: write, flush: flush)
    }

    mutating func mkdir(_ path: Span<UInt8>, mode: UInt64, uid: UInt64, gid: UInt64, read: ZFSRead,
                        write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> ZFSFile? {
        add(path, type: 0o040000, mode: mode, uid: uid, gid: gid, read: read, write: write, flush: flush)
    }

    mutating func link(_ source: Span<UInt8>, to destination: Span<UInt8>, read: ZFSRead,
                       write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool,
                       aliasesVerified: Bool = false) -> Bool {
        guard writable, let file = info(source, read: read), file.regular, file.editable,
              file.mode & 0o6000 == 0, file.links > 0, file.links < 32767,
              file.links == 1 || aliasesVerified || intent.created(file.object),
              let (parent, index, value) = entry(destination, read: read), value == nil,
              editableDirectory(parent, read: read) else { return false }
        let name = destination.extracting(index..<destination.count)
        return intent.append(file.object, on: disk, at: parent, bytes: name, operation: .link,
                             read: read, write: write, flush: flush)
    }

    mutating func symlink(_ path: Span<UInt8>, target: Span<UInt8>, uid: UInt64, gid: UInt64,
                          read: ZFSRead, write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> ZFSFile? {
        add(path, type: 0o120000, mode: 0o777, uid: uid, gid: gid, target: target,
            read: read, write: write, flush: flush)
    }

    mutating func setattr(_ path: Span<UInt8>, mode: UInt64, uid: UInt64, gid: UInt64,
                          read: ZFSRead, write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool,
                          aliasesVerified: Bool = false) -> ZFSFile? {
        guard writable, mode <= 0o1777, uid < UInt32.max, gid < UInt32.max,
              let file = info(path, read: read), file.editable,
              file.directory || ((file.regular || file.symlink) && file.links > 0 &&
                  (file.links == 1 || aliasesVerified || intent.created(file.object))) else { return nil }
        let operation = ZFSIntent.Operation.setattr(mode: mode, uid: uid, gid: gid)
        guard intent.append(file.object, on: disk, at: 0, bytes: Span(), operation: operation,
                            read: read, write: write, flush: flush) else { return nil }
        return adjusted(file)
    }

    // The VFS resolves symlinks unless AT_SYMLINK_NOFOLLOW was requested.
    // Seconds retain the signed time_t bit pattern, including pre-epoch dates.
    mutating func setTimes(_ path: Span<UInt8>, access: (UInt64, UInt64)?, modified: (UInt64, UInt64)?,
                           read: ZFSRead, write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool,
                           aliasesVerified: Bool = false) -> ZFSFile? {
        guard let file = info(path, read: read) else { return nil }
        if access == nil && modified == nil { return file }
        guard writable, file.editable,
              file.directory || ((file.regular || file.symlink) && file.links > 0 &&
                  (file.links == 1 || aliasesVerified || intent.created(file.object))) else { return nil }
        let operation = ZFSIntent.Operation.setTimes(access: access, modified: modified)
        guard intent.append(file.object, on: disk, at: 0, bytes: Span(), operation: operation,
                            read: read, write: write, flush: flush) else { return nil }
        return adjusted(file)
    }

    private mutating func editableDirectory(_ id: UInt64, read: ZFSRead) -> Bool {
        if intent.created(id) { return intent.links(id, base: 1) != 0 }
        // Neither type nor immutable flags can change in a log record.
        // Recounting the children adds no information to this check.
        guard let node = meta.object(id, on: disk, cache: &cache, read: read),
              let parent = attributes(node, object: id, read: read) else { return false }
        return parent.directory && parent.editable
    }

    private mutating func add(_ path: Span<UInt8>, type: UInt64, mode: UInt64, uid: UInt64, gid: UInt64,
                              target: Span<UInt8> = Span(), read: ZFSRead,
                              write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> ZFSFile? {
        guard writable, mode & ~(type | 0o1777) == 0, uid < UInt32.max, gid < UInt32.max,
              let (parent, index, value) = entry(path, read: read), value == nil,
              editableDirectory(parent, read: read), let object = unusedObject() else { return nil }
        let name = path.extracting(index..<path.count)
        let attrs = ZFSIntent.Creation(mode: mode | type, uid: uid, gid: gid, time: disk.timestamp)
        guard intent.append(object, on: disk, at: parent, bytes: name, operation: .create(attrs),
                            target: target, read: read,
                            write: write, flush: flush) else { return nil }
        return created(object, attrs)
    }

    mutating func unlink(_ path: Span<UInt8>, read: ZFSRead,
                         write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard writable, let (parent, index, file) = entry(path, read: read),
              let file, file.regular || file.symlink, file.links > 0, file.editable,
              editableDirectory(parent, read: read) else { return false }
        return intent.append(file.object, on: disk, at: parent, bytes: path.extracting(index..<path.count),
                             operation: .remove(directory: false), read: read, write: write, flush: flush)
    }

    mutating func rmdir(_ path: Span<UInt8>, read: ZFSRead,
                        write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard writable, let (parent, index, file) = entry(path, read: read),
              let file, file.directory, file.object != rootID, file.editable,
              editableDirectory(parent, read: read) else { return false }
        var empty = true
        guard visit(in: path, read: read, { _, _ in empty = false; return false }), empty else { return false }
        parentCache.length = 0
        return intent.append(file.object, on: disk, at: parent, bytes: path.extracting(index..<path.count),
                             operation: .remove(directory: true), read: read, write: write, flush: flush)
    }

    // A single TX_RENAME makes both names visible atomically on replay.
    // Components are canonical and we never follow symlinks or create
    // directory hard links. A component-aligned prefix would form a cycle.
    mutating func rename(_ source: Span<UInt8>, to destination: Span<UInt8>, read: ZFSRead,
                         write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard writable, let (parent, index, from) = entry(source, read: read),
              let from, from.regular || from.symlink || from.directory, from.links > 0,
              from.object != rootID, from.editable, editableDirectory(parent, read: read),
              let (other, start, to) = entry(destination, read: read),
              parent == other || editableDirectory(other, read: read) else { return false }
        if from.directory, destination.count > source.count, destination[source.count] == 47,
           source.zfsEquals(destination.extracting(0..<source.count)) { return false }
        if let to {
            guard to.directory == from.directory, to.directory || to.regular || to.symlink,
                  to.links > 0, to.editable else { return false }
            if to.object == from.object { return true }
            if to.directory {
                var empty = true
                guard visit(in: destination, read: read, { _, _ in empty = false; return false }), empty
                    else { return false }
            }
        }
        if from.directory { parentCache.length = 0 }
        let target = destination.extracting(start..<destination.count)
        return intent.append(from.object, on: disk, at: parent, bytes: source.extracting(index..<source.count),
                             operation: .rename(replacing: to?.object ?? 0, into: other, directory: from.directory),
                             target: target, read: read,
                             write: write, flush: flush)
    }

    mutating func readLink(_ file: ZFSFile, into bytes: inout MutableSpan<UInt8>, read: ZFSRead) -> Int? {
        guard file.identity == identity, file.symlink else { return nil }
        if intent.created(file.object) {
            guard file.generation == txg + 1 else { return nil }
            return intent.readLink(file.object, into: &bytes, read: read)
        }
        guard let node = meta.object(file.object, on: disk, cache: &cache, read: read),
              let current = attributes(node, object: file.object, read: read), current.symlink,
              current.generation == file.generation, current.size > 0, current.size < 1024 else { return nil }
        let n = min(bytes.count, Int(current.size))
        if current.linkOffset != 0 {
            for i in 0..<n { bytes[i] = node.raw[current.linkOffset + i] }
            return n
        }
        // DNODE_FLAG_SPILL_BLKPTR reserves the final 128 bytes of this
        // fixed-size dnode. Verify a DMU_OT_SA block with a layout that
        // stores ZPL_SYMLINK alone and matches the znode's exact length.
        guard node.raw[7] & 4 != 0 else { return nil }
        let pointer = ZFSPointer(node.raw.span, 384)
        var spill = ZFSBuffer(repeating: 0)
        guard pointer.logical >= Int(current.size) + 8,
              disk.fetch(pointer, type: 44, level: 0, into: &spill, read: read),
              spill.span.zfs32(0) == 0x2f505a,
              spill.span.zfs16(6) == Int(current.size) else { return nil }
        let info = spill.span.zfs16(4)
        guard info >> 10 == 1, let layout = saLayout(info, read: read),
              layout.count == 1, layout.attributes[0] == 17 else { return nil }
        for i in 0..<n { bytes[i] = spill[8 + i] }
        return n
    }

    mutating func read(_ file: ZFSFile, offset: UInt64, into bytes: inout MutableSpan<UInt8>, read: ZFSRead) -> Int? {
        guard file.identity == identity, file.regular else { return nil }
        var copied = 0, base: UInt64 = 0
        if !intent.created(file.object) {
            guard let node = meta.object(file.object, on: disk, cache: &cache, read: read),
                  let current = attributes(node, object: file.object, read: read),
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

    // Log-created objects cannot alias a committed boot executable. For
    // older files the VFS must check every alias before permitting writes.
    private mutating func current(_ file: ZFSFile, aliasesVerified: Bool, read: ZFSRead) -> Bool {
        guard file.identity == identity, file.regular, writable else { return false }
        if intent.created(file.object) {
            return file.generation == txg + 1 && intent.links(file.object, base: 1) > 0
        }
        guard let node = meta.object(file.object, on: disk, cache: &cache, read: read),
              let attrs = attributes(node, object: file.object, read: read) else { return false }
        let links = intent.links(file.object, base: attrs.links)
        return attrs.editable && file.generation == attrs.generation && links > 0 && (links == 1 || aliasesVerified)
    }

    mutating func canOverwrite(_ file: ZFSFile, read: ZFSRead) -> Bool {
        current(file, aliasesVerified: false, read: read)
    }

    mutating func write(_ file: ZFSFile, offset: UInt64, from bytes: Span<UInt8>, read: ZFSRead,
                        write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard bytes.count <= Self.maxWriteSize * remainingTransactions else { return false }
        return writeSome(file, offset: offset, from: bytes, read: read, write: write, flush: flush) == bytes.count
    }

    // One immediate TX_WRITE per block. On partial I/O report exactly
    // the prefix committed, flushed and verified before the failure.
    mutating func writeSome(_ file: ZFSFile, offset: UInt64, from bytes: Span<UInt8>, read: ZFSRead,
                            write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool,
                            aliasesVerified: Bool = false) -> Int? {
        guard offset <= UInt64(Int64.max) - UInt64(bytes.count),
              current(file, aliasesVerified: aliasesVerified, read: read) else { return nil }
        var done = 0
        while done < bytes.count {
            let amount = min(bytes.count - done, intent.writeLimit)
            let end = done + amount
            guard amount > 0,
                  intent.appendWrites(file.object, on: disk, at: offset + UInt64(done),
                                      bytes: bytes.extracting(done..<end), read: read,
                                      write: write, flush: flush) else { return done == 0 ? nil : done }
            done = end
        }
        return done
    }

    mutating func truncate(_ file: ZFSFile, size: UInt64, read: ZFSRead,
                           write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool,
                           aliasesVerified: Bool = false) -> Bool {
        guard current(file, aliasesVerified: aliasesVerified, read: read) else { return false }
        return intent.append(file.object, on: disk, at: size, bytes: Span(), read: read, write: write, flush: flush)
    }

    func fileSize(_ path: Span<UInt8>, read: ZFSRead) -> UInt64? {
        var view = self
        guard let file = view.info(path, read: read), file.regular else { return nil }
        return file.size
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
#endif
