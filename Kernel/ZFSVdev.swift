// Single-disk OpenZFS vdev. All sectors are 512 bytes and
// relative to the partition. ZFSIntent handles intent log sectors.
typealias ZFSRead = (UInt64, inout MutableSpan<UInt8>) -> Bool
// Optionally read two sectors and a log range in one queue notification.
// nil means the device cannot group reads. A submitted failure is false.
#if hasFeature(Embedded)
// Keep the freestanding device binding free of retained closures.
struct ZFSValidationRead {
    func callAsFunction(_ a: UInt64, _ b: UInt64, _ start: UInt64,
                        _ pair: inout MutableSpan<UInt8>, _ data: inout MutableSpan<UInt8>) -> Bool? {
        #if NATIVE_DISK && !ZFS_ROTATION_TESTS
        VirtioBlock.readRootGroup(a, b, start, &pair, &data)
        #else
        nil
        #endif
    }
}
#else
typealias ZFSValidationRead = (UInt64, UInt64, UInt64, inout MutableSpan<UInt8>,
                               inout MutableSpan<UInt8>) -> Bool?
#endif
typealias ZFSBuffer = InlineArray<131072, UInt8>

// XDR nvlist in vdev_phys_t. Scan the encoded pair lengths, never the
// native nvpair sizes (which describe the unpacked representation).
private enum ZFSConfig {
    private static func scan(_ list: Span<UInt8>,
                             _ visit: (Span<UInt8>, Int, Int, Range<Int>) -> Bool) -> Bool {
        guard list.count >= 16, list.xdr32(0) == 0, list.xdr32(4) == 1 else { return false }
        var i = 8
        while i <= list.count - 8 {
            let size = list.xdr32(i)
            if size == 0 { return list.xdr32(i + 4) == 0 }
            guard size >= 24, size % 4 == 0, size <= list.count - i else { return false }
            let count = list.xdr32(i + 8)
            guard count > 0, count <= size - 20 else { return false }
            let name = list.extracting((i + 12)..<(i + 12 + count))
            let type = i + 12 + ((count + 3) & ~3)
            guard visit(name, list.xdr32(type), list.xdr32(type + 4), (type + 8)..<(i + size))
                else { return false }
            i += size
        }
        return false
    }

    static func field(_ list: Span<UInt8>, _ key: String, _ kind: Int) -> Range<Int>? {
        var result: Range<Int>?
        let ok = scan(list) { name, type, count, range in
            if name.zfsEquals(key.utf8Span.span) {
                guard result == nil, type == kind, count == 1 else { return false }
                result = range
            }
            return true
        }
        return ok ? result : nil
    }

    static func number(_ list: Span<UInt8>, _ key: String) -> UInt64? {
        guard let range = field(list, key, 8), range.count == 8 else { return nil }
        return list.zfs64(range.lowerBound).byteSwapped
    }

    static func supported(_ features: Span<UInt8>) -> Bool {
        scan(features) { name, type, count, range in
            guard type == 1, count == 0, range.isEmpty else { return false }
            return name.zfsEquals("com.delphix:hole_birth".utf8Span.span) ||
                   name.zfsEquals("com.delphix:embedded_data".utf8Span.span) ||
                   name.zfsEquals("com.klarasystems:vdev_zaps_v2".utf8Span.span)
        }
    }
}

struct ZFSPointer {
    var raw = InlineArray<128, UInt8>(repeating: 0)
    var logical: Int {
        raw.span[52] & 128 == 0 ? (raw.span.zfs16(48) + 1) * 512 : Int(raw.span.zfs32(48) & 0x1ff_ffff) + 1
    }
    var hole: Bool {
        if raw.span[52] & 128 != 0 { return false }
        for i in 0..<48 where raw.span[i] != 0 { return false }
        return true
    }

    init(_ block: Span<UInt8>, _ offset: Int) {
        for i in 0..<128 { raw[i] = block[offset + i] }
    }
}

struct ZFSVdev {
    let poolGUID: UInt64
    let diskGUID: UInt64
    let ashift: Int
    let allocationSectors: UInt64
    let msArray, msShift: UInt64
    private let exported: Bool
    private(set) var clean = false
    private let configTXG: UInt64
    private var primaryTrailer = InlineArray<40, UInt8>(repeating: 0)
    private var uberSector: UInt64 = 0
    var validationRead: ZFSValidationRead?
    private(set) var txg: UInt64 = 0
    private(set) var timestamp: UInt64 = 0
    private(set) var root: ZFSPointer?

    private init?(_ label: Span<UInt8>, sectors: UInt64) {
        guard label.count == 112 * 1024, label.zfs32(0) == 0x101 else { return nil }
        let config = label.extracting(4..<(label.count - 40))
        guard ZFSConfig.number(config, "version") == 5000,
              let state = ZFSConfig.number(config, "state"), state <= 1,
              let tx = ZFSConfig.number(config, "txg"), tx > 0,
              let pool = ZFSConfig.number(config, "pool_guid"), pool != 0,
              let disk = ZFSConfig.number(config, "guid"), disk != 0,
              ZFSConfig.number(config, "top_guid") == disk,
              ZFSConfig.number(config, "vdev_children") == 1,
              let tree = ZFSConfig.field(config, "vdev_tree", 19),
              let features = ZFSConfig.field(config, "features_for_read", 19),
              ZFSConfig.supported(config.extracting(features)) else { return nil }
        let vdev = config.extracting(tree)
        guard let kind = ZFSConfig.field(vdev, "type", 9), kind.count == 8,
              vdev.xdr32(kind.lowerBound) == 4,
              vdev.extracting((kind.lowerBound + 4)..<kind.upperBound).zfsEquals("disk".utf8Span.span),
              ZFSConfig.number(vdev, "guid") == disk, ZFSConfig.number(vdev, "id") == 0,
              let shift = ZFSConfig.number(vdev, "ashift"), (9...16).contains(shift),
              let size = ZFSConfig.number(vdev, "asize"), size > 0,
              size % 512 == 0, size / 512 <= sectors - 9216 else { return nil }
        poolGUID = pool
        diskGUID = disk
        ashift = Int(shift)
        allocationSectors = size / 512
        configTXG = tx
        for i in 0..<40 { primaryTrailer[i] = label[label.count - 40 + i] }
        exported = state == 1
        msArray = ZFSConfig.number(vdev, "metaslab_array") ?? 0
        msShift = ZFSConfig.number(vdev, "metaslab_shift") ?? 0
    }

    // Read at most a single ZFS record, in transfers small enough for
    // the virtio block queue. The caller has checked the entire range.
    private static func load(_ sector: UInt64, _ count: Int, into buf: inout ZFSBuffer, read: ZFSRead) -> Bool {
        var i = 0
        while i < count {
            let end = min(i + 65536, count)
            var part = buf.mutableSpan._consumingExtracting(i..<end)
            guard read(sector + UInt64(i / 512), &part) else { return false }
            i = end
        }
        return true
    }

    // Four 256 KiB labels. The first 16 KiB are reserved and bootenv,
    // followed by a 112 KiB config and the 128 KiB uberblock ring.
    static func select(sectors: UInt64, read: ZFSRead) -> Self? {
        let size = sectors & ~511
        guard size > 9216, size <= UInt64.max / 512 else { return nil }
        var selected: Self?
        var agreeing = 0
        var block = ZFSBuffer(repeating: 0)
        for index in 0..<4 {
            let base = index < 2 ? UInt64(index * 512) : size - UInt64((4 - index) * 512)
            guard load(base + 32, 112 * 1024, into: &block, read: read) else { continue }
            var candidate: Self
            do {
                let label = block.span.extracting(0..<(112 * 1024))
                guard ZFSBlock.label(label, offset: (base + 32) * 512),
                      let disk = Self(label, sectors: size) else { continue }
                candidate = disk
            }
            if let old = selected {
                guard old.poolGUID == candidate.poolGUID, old.diskGUID == candidate.diskGUID,
                      old.ashift == candidate.ashift else { return nil }
            }
            guard load(base + 256, 131072, into: &block, read: read) else { continue }
            let step = 1 << min(max(candidate.ashift, 10), 13)
            for i in stride(from: 0, to: 131072, by: step) {
                let ub = block.span.extracting(i..<(i + step))
                guard ub.zfs64(0) == 0xbab10c, ub.zfs64(8) == 5000,
                      ub.zfs64(24) == candidate.poolGUID &+ candidate.diskGUID else { continue }
                let tx = ub.zfs64(16), time = ub.zfs64(32)
                guard tx >= candidate.configTXG, tx > candidate.txg || (tx == candidate.txg && time > candidate.timestamp),
                      ZFSBlock.label(ub, offset: (base + 256) * 512 + UInt64(i)) else { continue }
                candidate.txg = tx
                candidate.timestamp = time
                candidate.uberSector = base + 256 + UInt64(i / 512)
                candidate.root = ZFSPointer(ub, 40)
            }
            // Reject write access unless all four exported labels agree
            // on both the allocator geometry and the current MOS.
            if candidate.exported, candidate.txg == candidate.configTXG {
                if let old = selected, old.txg == candidate.txg, old.timestamp == candidate.timestamp,
                   old.allocationSectors == candidate.allocationSectors,
                   old.msArray == candidate.msArray, old.msShift == candidate.msShift,
                   old.configTXG == candidate.configTXG,
                   let a = old.root, let b = candidate.root, a.raw.span.zfsEquals(b.raw.span) {
                    agreeing += 1
                } else {
                    agreeing = 1
                }
            }
            if candidate.txg > (selected?.txg ?? 0) ||
               (candidate.txg == selected?.txg && candidate.timestamp > (selected?.timestamp ?? 0)) {
                selected = candidate
            }
        }
        selected?.clean = agreeing == 4
        return selected
    }

    // An exclusive, stable device is still required. Detect replacement or
    // a new import before issuing a log write by checking both the primary
    // label signature and the selected MOS pointer against their originals.
    func stillExported(read: ZFSRead) -> Bool {
        guard clean, let root else { return false }
        var label = InlineArray<512, UInt8>(repeating: 0)
        var uber = InlineArray<512, UInt8>(repeating: 0)
        var a = label.mutableSpan, b = uber.mutableSpan
        return read(255, &a) && read(uberSector, &b) && matches(a.span, b.span, root)
    }

    private func matches(_ label: Span<UInt8>, _ uber: Span<UInt8>, _ root: ZFSPointer) -> Bool {
        label.count == 512 && uber.count == 512 &&
        label.extracting(472..<512).zfsEquals(primaryTrailer.span) &&
        uber.zfs64(16) == txg && uber.zfs64(32) == timestamp &&
        uber.extracting(40..<168).zfsEquals(root.raw.span)
    }

    // The validation window and both identity sectors are read from
    // the device. No record may be submitted before all three arrive.
    func validationWindow(_ start: UInt64, into window: inout MutableSpan<UInt8>,
                          read: ZFSRead) -> Bool {
        guard clean, let root else { return false }
        if let validationRead {
            var pair = InlineArray<1024, UInt8>(repeating: 0)
            var both = pair.mutableSpan
            if let ok = validationRead(255, uberSector, start, &both, &window) {
                guard ok, both.count == 1024 else { return false }
                return matches(both.span.extracting(0..<512), both.span.extracting(512..<1024), root)
            }
        }
        return stillExported(read: read) && read(start, &window)
    }

    // Verify a physical copy before decompression. The DVA offset excludes
    // the 4 MiB label/boot area and is in units of SPA_MINBLOCKSIZE.
    func fetch(_ pointer: ZFSPointer, type: UInt8, level: Int, into block: inout ZFSBuffer, read: ZFSRead) -> Bool {
        let bp = pointer.raw.span
        let logical = pointer.logical
        guard logical <= block.count, bp[54] == type, bp[55] & 0x1f == level,
              bp[55] & 0xa0 == 0x80, bp.zfs64(80) > 0, bp.zfs64(80) <= txg else { return false }
        var output = block.mutableSpan._consumingExtracting(0..<logical)
        let compression = bp[52] & 127
        if bp[52] & 128 != 0 {
            // Embedded payload skips the property and logical birth words.
            let n = Int(bp[51] >> 1) + 1
            guard n <= 112, bp[53] == 0, level == 0 else { return false }
            var data = InlineArray<112, UInt8>(repeating: 0)
            for i in 0..<n { data[i] = bp[i + (i < 48 ? 0 : i < 72 ? 8 : 16)] }
            return ZFSBlock.decode(compression, data.span.extracting(0..<n), into: &output)
        }
        let physical = bp.zfs16(50) + 1
        guard physical * 512 <= logical, compression != 2 || physical * 512 == logical else { return false }
        // The caller supplies private block scratch and discards it on
        // failure. Uncompressed reads can verify in place without allocating
        // and then copying another 128 KiB block for each record.
        return fetchCopies(bp, physical: physical, compression: compression, into: &output, read: read)
    }

    private func fetchCopies(_ bp: Span<UInt8>, physical: Int, compression: UInt8,
                             into output: inout MutableSpan<UInt8>, read: ZFSRead) -> Bool {
        for index in 0..<3 {
            let allocated = bp.zfs64(index * 16)
            let sector = bp.zfs64(index * 16 + 8)
            // A nonzero vdev ID, gang bit or grid number fails these bounds.
            guard allocated <= 0xff_ffff, allocated >= UInt64(physical),
                  sector <= allocationSectors, allocated <= allocationSectors - sector,
                  sector % (1 << (ashift - 9)) == 0 else { continue }
            if compression == 2 {
                var start = 0
                while start < output.count {
                    let end = min(start + 65536, output.count)
                    var part = output._mutatingExtracting(start..<end)
                    guard read(8192 + sector + UInt64(start / 512), &part) else { break }
                    start = end
                }
                if start == output.count, ZFSBlock.checksum(bp[53], output.span, bp.extracting(96..<128)) {
                    return true
                }
                continue
            }
            var data = ZFSBuffer(repeating: 0)
            guard Self.load(8192 + sector, physical * 512, into: &data, read: read) else { continue }
            let bytes = data.span.extracting(0..<(physical * 512))
            if ZFSBlock.checksum(bp[53], bytes, bp.extracting(96..<128)) {
                return ZFSBlock.decode(compression, bytes, into: &output)
            }
        }
        return false
    }
}
