// Read the committed boot filesystem of a FreeBSD-created OpenZFS pool.
// No writes, log replay, dataset mounts or symlink traversal. Callers
// provide a partition-relative sector reader and stable media throughout.
// Unsupported formats, invalid metadata and I/O failures return nil.
struct ZFS {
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
        return Self(cache: cache, disk: disk, meta: meta, root: root, layouts: layouts,
                    modeID: UInt16(truncatingIfNeeded: mode), sizeID: UInt16(truncatingIfNeeded: size))
    }

    // FreeBSD creates regular files with the first two eight-byte system
    // attributes MODE and SIZE. Validate this against the actual layout.
    private mutating func regularSize(_ node: ZFSNode, read: ZFSRead) -> UInt64? {
        let base = node.bonus
        guard node.type == 19, node.raw[4] == 44, node.bonusSize >= 24,
              node.raw.span.zfs32(base) == 0x2f505a else { return nil }
        let info = node.raw.span.zfs16(base + 4)
        let header = (info >> 10) * 8
        guard header >= 8, header + 16 <= node.bonusSize else { return nil }
        var number = max(1, info & 1023)
        var digits = InlineArray<4, UInt8>(repeating: 0)
        var start = 4
        repeat {
            start -= 1
            digits[start] = UInt8(number % 10) + 48
            number /= 10
        } while number != 0
        guard let layout = layouts.zap(digits.span.extracting(start..<4), on: disk, cache: &cache, read: read),
              layout.count >= 2, layout.attributes[0] == modeID, layout.attributes[1] == sizeID,
              node.raw.span.zfs64(base + header) & 0xf000 == 0x8000 else { return nil }
        return node.raw.span.zfs64(base + header + 8)
    }

    // Only absolute, component-by-component lookups in this dataset.
    private mutating func lookup(_ path: Span<UInt8>, read: ZFSRead) -> (ZFSNode, UInt64)? {
        guard path.count >= 2, path.count < 1024, path[0] == 47 else { return nil }
        var node = root, start = 1
        for i in 1...path.count {
            if i < path.count {
                if path[i] == 0 { return nil }
                if path[i] != 47 { continue }
            }
            let name = path.extracting(start..<i)
            guard node.type == 20, !name.isEmpty, name.count <= 255,
                  !name.zfsEquals(".".utf8Span.span), !name.zfsEquals("..".utf8Span.span),
                  let value = node.zap(name, on: disk, cache: &cache, read: read)?.scalar,
                  let next = meta.object(value & 0xffff_ffff_ffff, on: disk, cache: &cache, read: read)
                else { return nil }
            node = next
            start = i + 1
        }
        guard let size = regularSize(node, read: read) else { return nil }
        return (node, size)
    }

    func fileSize(_ path: Span<UInt8>, read: ZFSRead) -> UInt64? {
        var view = self
        return view.lookup(path, read: read)?.1
    }

    // Returns the byte count, including zero at EOF. Discard the complete
    // output on failure, as earlier verified records may have been copied.
    func read(_ path: Span<UInt8>, offset: UInt64, into bytes: inout MutableSpan<UInt8>, read: ZFSRead) -> Int? {
        var view = self
        guard let (node, size) = view.lookup(path, read: read) else { return nil }
        return view.copy(node, size: size, offset: offset, into: &bytes, read: read)
    }

    // Validate the boot manifest's file size before copying any bytes.
    // Retain verified metadata across successive loads from the same pool.
    mutating func readExact(_ path: Span<UInt8>, into bytes: inout MutableSpan<UInt8>, read: ZFSRead) -> Bool {
        guard let (node, size) = lookup(path, read: read), size == UInt64(bytes.count) else { return false }
        return copy(node, size: size, offset: 0, into: &bytes, read: read) == Int(size)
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
