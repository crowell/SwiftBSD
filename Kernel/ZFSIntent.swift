// A bounded OpenZFS ZIL writer for an exclusively owned, exported pool.
// Never change an existing record or a committed DMU block. The header
// points to a 4 KiB log block already allocated by OpenZFS. We link it
// once to an 8 KiB-per-record chain, with a zero tail. OpenZFS claims
// allocations born after the uberblock TXG when it imports the pool.
// SwiftBSD validates the chain on every open and overlays its operations
// until OpenZFS commits them. There is no allocator or log recycling here.
private typealias ZILBlock = InlineArray<8192, UInt8>

extension Span where Element == UInt8 {
    var zfsZero: Bool {
        for i in 0..<count where self[i] != 0 { return false }
        return true
    }
}

private extension InlineArray where Element == UInt8 {
    mutating func put(_ offset: Int, _ value: UInt64) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

struct ZFSIntent {
    struct Creation {
        let mode, uid, gid, time: UInt64
    }

    enum Entry {
        case base, missing, added(UInt64, Creation?)
    }

    enum Operation {
        case data, create(Creation), remove(directory: Bool), rename(replacing: UInt64)
    }

    private struct Record {
        // For namespace operations, offset identifies the directory.
        var kind: UInt64 = 0
        var object: UInt64 = 0
        var offset: UInt64 = 0
        var length: UInt64 = 0
        var nameHash: UInt64 = 0
        var targetLength = 0
        var targetHash: UInt64 = 0
        var replaced: UInt64 = 0
        var creation: Bool { kind == 1 || kind == 2 }
        var removal: Bool { kind == 5 || kind == 6 }
        var nameStart: Int { creation ? 288 : removal ? 224 : 232 }
        var targetStart: Int { nameStart + Int(length) + 1 }
    }

    private var enabled = false
    private var headed = false
    private var head: UInt64 = 0
    private var start: UInt64 = 0
    private var guid0: UInt64 = 0
    private var guid1: UInt64 = 0
    private var dataset: UInt64 = 0
    private var sequence: UInt64 = 0
    private var txg: UInt64 = 0
    private var records = InlineArray<1024, Record>(repeating: Record())
    private var count = 0
    // A boot may read thousands of unrelated vnodes after a large write.
    // A clear bit proves there are no records affecting that object. A set
    // bit is only a hint, so collisions still take the full checked path.
    private var changed = InlineArray<128, UInt64>(repeating: 0)
    private mutating func mark(_ id: UInt64) {
        changed[Int((id >> 6) & 127)] |= 1 << (id & 63)
    }

    private func affected(_ id: UInt64) -> Bool {
        changed[Int((id >> 6) & 127)] & (1 << (id & 63)) != 0
    }

    private mutating func remember(_ event: Record) {
        if event.creation { highestCreated = max(highestCreated, event.object) }
        mark(event.object)
        if event.creation || event.removal || event.kind == 8 { mark(event.offset) }
        if event.replaced != 0 { mark(event.replaced) }
        records[count] = event
        count += 1
    }

    private(set) var highestCreated: UInt64 = 0
    var writable: Bool { enabled && count < records.count }
    var remaining: Int { enabled ? records.count - count : 0 }
    var reservedBytes: UInt64 { headed ? UInt64(count + 1) * 8192 : 0 }

    // In the log spacemap each double-word extent uses 512-byte units
    // relative to its vdev. Rule out every touched metaslab, even for a
    // free, and reject unrecognized or incomplete extent encodings.
    private static func exclude(_ candidates: inout InlineArray<16384, Bool>, log: ZFSNode,
                                on disk: ZFSVdev, cache: inout ZFSCache, read: ZFSRead) -> Bool {
        guard log.type == 8, log.raw[4] == 7, log.bonusSize >= 24,
              log.blockSize > 0, log.lastBlock == 0 else { return false }
        let length = log.raw.span.zfs64(log.bonus + 8)
        var block = ZFSBuffer(repeating: 0)
        guard length <= UInt64(log.blockSize), length % 8 == 0,
              log.load(0, on: disk, into: &block, cache: &cache, read: read) else { return false }
        var i = 0
        while i < Int(length) {
            let word = block.span.zfs64(i)
            i += 8
            if word >> 62 == 2 { continue } // SM_DEBUG
            guard word >> 62 == 3, word & 0xff_ffff == 0, i < Int(length) else { return false }
            let start = block.span.zfs64(i) & 0x7fff_ffff_ffff_ffff
            let size = ((word >> 24) & 0xf_ffff_ffff) + 1
            guard start < disk.allocationSectors, size <= disk.allocationSectors - start else { return false }
            let first = start >> (disk.msShift - 9)
            let last = (start + size - 1) >> (disk.msShift - 9)
            guard last < candidates.count else { return false }
            for n in Int(first)...Int(last) { candidates[n] = false }
            i += 8
        }
        return true
    }

    // A populated metaslab can still contain completely untouched 16 MiB
    // regions. Decode only one-word space map entries, in ashift units
    // relative to that metaslab. Exclude both allocations and frees, even
    // when their net contribution is zero. Reject an inconsistent total.
    static func unusedRegion(_ words: Span<UInt8>, msShift: UInt64, ashift: Int,
                             allocated: UInt64) -> UInt64? {
        guard (24...34).contains(msShift), (9...12).contains(ashift), !words.isEmpty,
              words.count <= 131072, words.count % 8 == 0 else { return nil }
        var touched = InlineArray<1024, Bool>(repeating: false)
        let capacity: UInt64 = 1 << (Int(msShift) - ashift)
        var used: UInt64 = 0
        for i in stride(from: 0, to: words.count, by: 8) {
            let entry = words.zfs64(i)
            if entry >> 62 == 2 { continue }
            guard entry >> 63 == 0 else { return nil }
            let start = entry >> 16, run = (entry & 0x7fff) + 1
            guard start < capacity, run <= capacity - start else { return nil }
            if entry & 0x8000 == 0 {
                guard run <= capacity - used else { return nil }
                used += run
            } else {
                guard run <= used else { return nil }
                used -= run
            }
            let first = Int(start >> (24 - ashift))
            let last = Int((start + run - 1) >> (24 - ashift))
            for j in first...last { touched[j] = true }
        }
        guard used << ashift == allocated else { return nil }
        let regions = 1 << (msShift - 24)
        for i in stride(from: regions - 1, through: 0, by: -1) where !touched[i] {
            return UInt64(i) << (24 - 9)
        }
        return nil
    }

    // A zero entry in the metaslab array means no persistent space map.
    // Check the log spacemap ZAP as well, or there could still be
    // outstanding allocation records. After replay OpenZFS may own the
    // previous log's metaslab. Prefer a completely unused metaslab.
    private static func pristine(_ mos: ZFSNode, head: UInt64, on disk: ZFSVdev, cache: inout ZFSCache,
                                 read: ZFSRead) -> UInt64? {
        var buf = ZFSBuffer(repeating: 0)
        guard (24...34).contains(disk.msShift), disk.msArray > 0,
              let directory = mos.object(1, on: disk, cache: &cache, read: read),
              let id = directory.value("com.delphix:log_spacemap_zap", on: disk, cache: &cache, read: read),
              let zap = mos.object(id, on: disk, cache: &cache, read: read),
              zap.type == 196, zap.lastBlock == 0,
              zap.load(0, on: disk, into: &buf, cache: &cache, read: read),
              buf.span.zfs64(0) == 0x8000_0000_0000_0003,
              zap.blockSize <= 4096,
              let maps = mos.object(disk.msArray, on: disk, cache: &cache, read: read),
              maps.type == 2, maps.lastBlock == 0,
              maps.load(0, on: disk, into: &buf, cache: &cache, read: read) else { return nil }
        let shift = disk.msShift - 9
        let slabs = disk.allocationSectors >> shift
        var candidates = InlineArray<16384, Bool>(repeating: false)
        guard slabs >= 2, slabs <= UInt64(maps.blockSize / 8), slabs <= candidates.count else { return nil }
        for i in 1..<Int(slabs) {
            candidates[i] = UInt64(i) != head >> shift
        }
        guard zap.load(0, on: disk, into: &buf, cache: &cache, read: read) else { return nil }
        for i in stride(from: 64, to: zap.blockSize, by: 64) where buf[i + 14] != 0 {
            guard let log = mos.object(buf.span.zfs64(i), on: disk, cache: &cache, read: read),
                  exclude(&candidates, log: log, on: disk, cache: &cache, read: read) else { return nil }
        }
        guard maps.load(0, on: disk, into: &buf, cache: &cache, read: read) else { return nil }
        let order = stride(from: Int(slabs) - 1, through: 1, by: -1)
        for i in order where candidates[i] && buf.span.zfs64(i * 8) == 0 {
            return UInt64(i) << shift
        }
        // Bound fallback I/O on a long-lived pool with no empty metaslabs.
        var words = ZFSBuffer(repeating: 0)
        var checked = 0
        for i in order where candidates[i] {
            checked += 1
            guard checked <= 32,
                  let map = mos.object(buf.span.zfs64(i * 8), on: disk, cache: &cache, read: read),
                  map.type == 8, map.raw[4] == 7, map.bonusSize >= 24 else { return nil }
            let length = map.raw.span.zfs64(map.bonus + 8)
            if map.lastBlock != 0 || length == 0 || length > map.blockSize { continue }
            guard map.load(0, on: disk, into: &words, cache: &cache, read: read) else { return nil }
            if let relative = unusedRegion(words.span.extracting(0..<Int(length)), msShift: disk.msShift,
                                           ashift: disk.ashift, allocated: map.raw.span.zfs64(map.bonus + 16)) {
                return (UInt64(i) << shift) + relative
            }
        }
        return nil
    }

    mutating func open(_ root: ZFSPointer, dataset id: UInt64, mos: ZFSNode, meta: ZFSNode,
                       on disk: ZFSVdev, cache: inout ZFSCache, read: ZFSRead) -> Bool {
        var objectSet = ZFSBuffer(repeating: 0)
        guard disk.fetch(root, type: 11, level: 0, into: &objectSet, read: read) else { return false }
        let bp = objectSet.span.extracting(528..<656)
        // Only single-DVA, little-endian, uncompressed ZILOG2 log heads.
        guard bp.zfs64(0) == 8, bp.zfs64(48) == 0x8009_0902_0007_0007,
              bp.extracting(16..<48).zfsZero, bp.extracting(56..<80).zfsZero,
              bp.zfs64(80) > 0, bp.zfs64(80) <= disk.txg, bp.zfs64(88) == 0,
              bp.zfs64(112) == id, bp.zfs64(120) > 0, bp.zfs64(120) < UInt64.max - 2048,
              disk.txg < UInt64.max, disk.allocationSectors >= 8, disk.ashift <= 12,
              bp.zfs64(8) <= disk.allocationSectors - 8, bp.zfs64(8) % 8 == 0,
              objectSet.span.extracting(512..<528).zfsZero,
              objectSet.span.extracting(656..<704).zfsZero else { return true }
        head = bp.zfs64(8)
        guid0 = bp.zfs64(96)
        guid1 = bp.zfs64(104)
        dataset = id
        sequence = bp.zfs64(120)
        txg = disk.txg + 1
        var buf = ZILBlock(repeating: 0)
        guard load(-1, into: &buf, read: read) else { return false }
        let empty = buf.span.zfsZero
        // OpenZFS can reuse an old block with a different chain verifier.
        // Do not write to it or attempt replay of a foreign log.
        if !empty && buf.span.zfs64(104) != guid0 && buf.span.zfs64(112) != guid1 {
            // Do not silently ignore a damaged continuation of this TXG.
            return buf.span.zfs64(88) != txg || buf.span.zfs64(136) != 184
        }
        guard let first = Self.pristine(mos, head: head, on: disk, cache: &cache, read: read) else { return empty }
        start = first
        enabled = disk.clean
        if empty {
            // Refuse to initialize a new chain over stale log data. A
            // zeroed head with surviving records is not a clean log.
            guard load(0, into: &buf, read: read) else { return false }
            if !buf.span.zfsZero {
                enabled = false
                if buf.span.zfs64(104) == guid0 || buf.span.zfs64(112) == guid1 { return false }
            }
            return true
        }
        guard valid(-1, block: &buf), buf.span.zfs64(136) == 184 else { return false }
        headed = true
        while count <= records.count {
            guard load(count, into: &buf, read: read) else { return false }
            if buf.span.zfsZero {
                if count == records.count { return true }
                // A blank inside a longer chain must not silently discard
                // its successors, even with a torn or zeroed sector.
                guard load(count + 1, into: &buf, read: read) else { return false }
                if !buf.span.zfsZero {
                    enabled = false
                    if buf.span.zfs64(104) == guid0 || buf.span.zfs64(112) == guid1 { return false }
                }
                return true
            }
            guard count < records.count, valid(count, block: &buf),
                  var event = decode(count, buf.span) else { return false }
            // Removal and rename records store names only. Resolve
            // them against prior log entries and the committed ZAP.
            if event.removal || event.kind == 8 {
                let name = buf.span.extracting(event.nameStart..<(event.nameStart + Int(event.length)))
                guard let original = resolve(event.offset, name: name, meta: meta, on: disk,
                                             cache: &cache, read: read), original != 0 else { return false }
                event.object = original
                if event.kind == 8 {
                    let end = event.targetStart + event.targetLength
                    let target = buf.span.extracting(event.targetStart..<end)
                    guard let id = resolve(event.offset, name: target, meta: meta, on: disk,
                                           cache: &cache, read: read), id != original else { return false }
                    event.replaced = id
                }
            }
            remember(event)
        }
        return false
    }

    private func resolve(_ parent: UInt64, name: Span<UInt8>, meta: ZFSNode, on disk: ZFSVdev,
                         cache: inout ZFSCache, read: ZFSRead) -> UInt64? {
        switch find(parent, name: name, read: read) {
        case .base:
            if created(parent) { return 0 }
            guard let dir = meta.object(parent, on: disk, cache: &cache, read: read), dir.type == 20,
                  let match = dir.zap(name, on: disk, cache: &cache, read: read), match.count == 0
                else { return nil }
            return (match.scalar ?? 0) & 0xffff_ffff_ffff
        case .missing: return 0
        case let .added(object, _): return object
        case nil: return nil
        }
    }

    // Index -1 is the existing head. Every other offset is derived from
    // validated pool geometry, never from an uncommitted next-block DVA.
    private func sector(_ index: Int) -> UInt64 {
        8192 + (index < 0 ? head : start + UInt64(index) * 16)
    }

    private func load(_ index: Int, into buf: inout ZILBlock, read: ZFSRead) -> Bool {
        var bytes = buf.mutableSpan._consumingExtracting(0..<(index < 0 ? 4096 : 8192))
        return read(sector(index), &bytes)
    }

    private func verifier(_ index: Int, at offset: Int, in buf: inout ZILBlock) {
        buf.put(offset, guid0)
        buf.put(offset + 8, guid1)
        buf.put(offset + 16, dataset)
        buf.put(offset + 24, sequence + UInt64(index + 1))
    }

    private func link(_ index: Int, into buf: inout ZILBlock) {
        buf.put(8, 16)
        buf.put(16, sector(index + 1) - 8192)
        buf.put(56, 0x8009_0902_000f_000f)
        buf.put(88, txg)
        verifier(index + 1, at: 104, in: &buf)
        buf.put(144, 0x0210_da7a_b10c_7a11)
    }

    // zio_checksum.c rounds zc_nused up to ZIL_MIN_BLKSZ and substitutes
    // the current block's verifier for zec_cksum before Fletcher-4.
    private func seal(_ index: Int, block: inout ZILBlock) {
        verifier(index, at: 152, in: &block)
        let size = block.span.zfs64(136) <= 4096 ? 4096 : 8192
        let (a, b, c, d) = ZFSBlock.fletcher4(block.span.extracting(0..<size))
        block.put(152, a)
        block.put(160, b)
        block.put(168, c)
        block.put(176, d)
    }

    private func valid(_ index: Int, block: inout ZILBlock) -> Bool {
        let used = block.span.zfs64(136)
        guard used >= 184, used <= (index < 0 ? 4096 : 8192),
              block.span.extracting(Int(used)..<8192).zfsZero else { return false }
        var expected = ZILBlock(repeating: 0)
        link(index, into: &expected)
        expected.put(136, used)
        for i in 152..<184 { expected[i] = block[i] }
        seal(index, block: &block)
        return block.span.extracting(0..<184).zfsEquals(expected.span.extracting(0..<184))
    }

    private static func nameEnd(_ data: Span<UInt8>, start: Int, limit: Int) -> Int? {
        var i = start
        while i < limit && data[i] != 0 && data[i] != 47 { i += 1 }
        guard i > start, i - start <= 255, i < limit, data[i] == 0 else { return nil }
        let name = data.extracting(start..<i)
        if name.zfsEquals(".".utf8Span.span) || name.zfsEquals("..".utf8Span.span) { return nil }
        return i
    }

    private func decode(_ index: Int, _ data: Span<UInt8>) -> Record? {
        let used = data.zfs64(136), kind = data.zfs64(184)
        guard used >= 232, data.zfs64(192) == used - 184, data.zfs64(200) == txg,
              data.zfs64(208) == UInt64(index + 1), data.zfs64(216) > 0 else { return nil }
        let a = data.zfs64(216), b = data.zfs64(224), n = data.zfs64(232)
        if kind == 1 || kind == 2 || kind == 5 || kind == 6 || kind == 8 {
            var event = Record(kind: kind, offset: a)
            if event.creation {
                guard b > 1, b < 1 << 48, n & ~0o777 == (kind == 1 ? 0o100000 : 0o040000),
                      data.zfs64(256) == txg, data.zfs64(272) == 0, data.zfs64(280) == 0 else { return nil }
                event.object = b
            }
            let start = event.nameStart
            guard let end = Self.nameEnd(data, start: start, limit: Int(used)) else { return nil }
            event.length = UInt64(end - start)
            event.nameHash = Self.key(data.extracting(start..<end))
            var last = end
            if kind == 8 {
                guard a == b, let tail = Self.nameEnd(data, start: end + 1, limit: Int(used))
                    else { return nil }
                event.targetLength = tail - (end + 1)
                event.targetHash = Self.key(data.extracting((end + 1)..<tail))
                last = tail
            }
            guard last < used, ((last + 8) & ~7) == Int(used),
                  data.extracting(last..<Int(used)).zfsZero else { return nil }
            return event
        }
        guard b <= UInt64(Int64.max) else { return nil }
        if kind == 9 {
            guard n > 0, n <= 4096, n <= UInt64(Int64.max) - b,
                  used == 376 + ((n + 7) & ~7), data.extracting(240..<376).zfsZero else { return nil }
        } else if kind != 10 || used != 240 || n != 0 { return nil }
        return Record(kind: kind, object: a, offset: b, length: n)
    }

    // Append only to the checked blank tail and leave a blank successor.
    // After any uncertain result disable writes until a fresh open.
    private func commit(_ index: Int, block: inout ZILBlock, read: ZFSRead,
                        write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        link(index, into: &block)
        seal(index, block: &block)
        var buf = ZILBlock(repeating: 0)
        return load(index + 1, into: &buf, read: read) && buf.span.zfsZero &&
               load(index, into: &buf, read: read) && buf.span.zfsZero &&
               write(sector(index), block.span.extracting(0..<(index < 0 ? 4096 : 8192))) && flush() &&
               load(index, into: &buf, read: read) && buf.span.zfsEquals(block.span)
    }

    mutating func append(_ object: UInt64, on disk: ZFSVdev, at offset: UInt64, bytes: Span<UInt8>,
                         operation: Operation = .data, target: Span<UInt8> = Span(),
                         read: ZFSRead, write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard writable, object > 0, bytes.count <= 4096 else { return false }
        let n = UInt64(bytes.count)
        var block = ZILBlock(repeating: 0)
        switch operation {
        case .rename:
            guard n > 0 && n <= 255 && !target.isEmpty && target.count <= 255 else { return false }
            block.put(136, 232 + ((n + UInt64(target.count) + 9) & ~7))
            block.put(184, 8)
            block.put(216, offset)
            block.put(224, offset)
            for i in 0..<bytes.count { block[232 + i] = bytes[i] }
            for i in 0..<target.count { block[233 + bytes.count + i] = target[i] }
        case let .remove(directory):
            guard n > 0 && n <= 255 else { return false }
            block.put(136, 224 + ((n + 8) & ~7))
            block.put(184, directory ? 6 : 5)
            block.put(216, offset)
            for i in 0..<bytes.count { block[224 + i] = bytes[i] }
        case let .create(create):
            guard n > 0 && n <= 255 else { return false }
            block.put(136, 288 + ((n + 8) & ~7))
            block.put(184, create.mode & 0o040000 != 0 ? 2 : 1)
            block.put(216, offset)
            block.put(224, object)
            block.put(232, create.mode)
            block.put(240, create.uid)
            block.put(248, create.gid)
            block.put(256, txg)
            block.put(264, create.time)
            for i in 0..<bytes.count { block[288 + i] = bytes[i] }
        case .data:
            block.put(136, n == 0 ? 240 : 376 + ((n + 7) & ~7))
            block.put(184, n == 0 ? 10 : 9)
            block.put(216, object)
            block.put(224, offset)
            block.put(232, n)
            for i in 0..<bytes.count { block[376 + i] = bytes[i] }
        }
        block.put(192, block.span.zfs64(136) - 184)
        block.put(200, txg)
        block.put(208, UInt64(count + 1))
        guard var event = decode(count, block.span) else { return false }
        event.object = object
        if case let .rename(replacing) = operation { event.replaced = replacing }
        enabled = false
        guard disk.stillExported(read: read) else { return false }
        if headed {
            var previous = ZILBlock(repeating: 0)
            guard load(count - 1, into: &previous, read: read),
                  valid(count - 1, block: &previous) else { return false }
        } else {
            var first = ZILBlock(repeating: 0)
            first.put(136, 184)
            guard commit(-1, block: &first, read: read, write: write, flush: flush) else { return false }
            headed = true
        }
        guard commit(count, block: &block, read: read, write: write, flush: flush) else { return false }
        remember(event)
        enabled = true
        return true
    }

    func size(_ object: UInt64, base: UInt64) -> UInt64 {
        guard affected(object) else { return base }
        var current = base
        for i in 0..<count where records[i].object == object {
            let op = records[i]
            if op.kind == 10 { current = op.offset }
            if op.kind == 9 { current = max(current, op.offset + op.length) }
        }
        return current
    }

    func overlay(_ object: UInt64, offset: UInt64, count n: Int, into bytes: inout MutableSpan<UInt8>,
                 read: ZFSRead) -> Bool {
        guard affected(object) else { return true }
        let end = offset + UInt64(n)
        var block = ZILBlock(repeating: 0)
        for i in 0..<count where records[i].object == object {
            let op = records[i]
            let low = max(offset, op.offset)
            if low >= end { continue }
            if op.kind == 10 {
                for j in Int(low - offset)..<n { bytes[j] = 0 }
            } else if op.kind == 9 {
                let high = min(end, op.offset + op.length)
                if high <= low { continue }
                guard load(i, into: &block, read: read), valid(i, block: &block) else { return false }
                for j in 0..<Int(high - low) {
                    bytes[Int(low - offset) + j] = block[376 + Int(low - op.offset) + j]
                }
            }
        }
        return true
    }

    func created(_ object: UInt64) -> Bool {
        guard affected(object) else { return false }
        for i in 0..<count where records[i].object == object && records[i].creation { return true }
        return false
    }

    func removed(_ object: UInt64) -> Bool {
        guard affected(object) else { return false }
        for i in 0..<count {
            let op = records[i]
            if (op.removal && op.object == object) || (op.kind == 8 && op.replaced == object) { return true }
        }
        return false
    }

    func moved(_ object: UInt64, after index: Int = -1) -> Bool {
        guard affected(object) else { return false }
        for i in (index + 1)..<count where records[i].kind == 8 && records[i].object == object {
            return true
        }
        return false
    }

    func directoryCounts(_ object: UInt64, size: UInt64, links: UInt64) -> (UInt64, UInt64) {
        guard affected(object) else { return (size, links) }
        var n = size, l = links
        for i in 0..<count where records[i].offset == object {
            switch records[i].kind {
            case 1: if n < .max { n += 1 }
            case 2:
                if n < .max { n += 1 }
                if l < .max { l += 1 }
            case 5: if n > 2 { n -= 1 }
            case 6:
                if n > 2 { n -= 1 }
                if l > 2 { l -= 1 }
            case 8: if records[i].replaced != 0 && n > 2 { n -= 1 }
            default: break
            }
        }
        return (n, l)
    }

    // Only a filter. Every candidate is checked against the full name
    // in its verified record before using the object or tombstone.
    private static func key(_ name: Span<UInt8>) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for i in 0..<name.count { hash = (hash ^ UInt64(name[i])) &* 1099511628211 }
        return hash
    }

    private static func attrs(_ block: Span<UInt8>) -> Creation {
        Creation(mode: block.zfs64(232), uid: block.zfs64(240), gid: block.zfs64(248), time: block.zfs64(264))
    }

    private func original(_ object: UInt64, read: ZFSRead) -> Entry? {
        for i in 0..<count where records[i].creation && records[i].object == object {
            var block = ZILBlock(repeating: 0)
            guard load(i, into: &block, read: read), valid(i, block: &block) else { return nil }
            return .added(object, Self.attrs(block.span))
        }
        return .added(object, nil)
    }

    func find(_ parent: UInt64, name: Span<UInt8>, read: ZFSRead) -> Entry? {
        guard affected(parent) else { return .base }
        let hash = Self.key(name)
        var block = ZILBlock(repeating: 0)
        var index = count
        while index > 0 {
            index -= 1
            let op = records[index]
            if op.offset != parent || !(op.creation || op.removal || op.kind == 8) { continue }
            let source = op.length == name.count && op.nameHash == hash
            let target = op.kind == 8 && op.targetLength == name.count && op.targetHash == hash
            if !source && !target { continue }
            guard load(index, into: &block, read: read), valid(index, block: &block) else { return nil }
            if source && name.zfsEquals(block.span.extracting(op.nameStart..<(op.nameStart + name.count))) {
                return op.creation ? .added(op.object, Self.attrs(block.span)) : .missing
            }
            if target && name.zfsEquals(block.span.extracting(op.targetStart..<(op.targetStart + name.count))) {
                return original(op.object, read: read)
            }
        }
        return .base
    }

    func visit(_ parent: UInt64, read: ZFSRead, _ body: (Span<UInt8>, UInt64, Creation?) -> Bool) -> Bool {
        guard affected(parent) else { return true }
        var block = ZILBlock(repeating: 0)
        for i in 0..<count where records[i].offset == parent {
            let op = records[i]
            if !op.creation && op.kind != 8 { continue }
            if removed(op.object) || moved(op.object, after: i) { continue }
            guard load(i, into: &block, read: read), valid(i, block: &block) else { return false }
            if op.creation {
                let name = block.span.extracting(288..<(288 + Int(op.length)))
                if !body(name, op.object, Self.attrs(block.span)) { break }
            } else {
                guard case let .added(_, attrs) = original(op.object, read: read) else { return false }
                let name = block.span.extracting(op.targetStart..<(op.targetStart + op.targetLength))
                if !body(name, op.object, attrs) { break }
            }
        }
        return true
    }
}
