// Fixed-size dnodes only. Traverse indirect blocks iteratively, replacing
// each scratch block only after copying its selected child pointer.
struct ZFSNode {
    private(set) var raw = InlineArray<512, UInt8>(repeating: 0)
    var type: UInt8 { raw[0] }
    var blockSize: Int { raw.span.zfs16(8) * 512 }
    var lastBlock: UInt64 { raw.span.zfs64(16) }
    // FreeBSD's dmu_object_size_from_db rounds dn_used to 512-byte
    // units and includes the dnode itself. We accept single-slot nodes.
    var allocatedBlocks: UInt64? {
        let used = raw.span.zfs64(24)
        let sectors = raw[7] & 1 == 0 ? used : (used >> 9) + ((used >> 8) & 1)
        return sectors < Int64.max ? sectors + 1 : nil
    }
    var bonus: Int { 64 + Int(raw[3]) * 128 }
    var bonusSize: Int { raw.span.zfs16(10) }

    init?(_ bytes: Span<UInt8>, at offset: Int) {
        guard offset >= 0, offset <= bytes.count - 512 else { return nil }
        for i in 0..<512 { raw[i] = bytes[offset + i] }
        guard type != 0, raw[12] == 0, raw[3] <= 3,
              bonus + bonusSize <= 512 - (raw[7] & 4 == 0 ? 0 : 128) else { return nil }
    }

    func load(_ id: UInt64, on disk: ZFSVdev, into block: inout ZFSBuffer, cache: inout ZFSCache, read: ZFSRead) -> Bool {
        let levels = Int(raw[2]), shift = Int(raw[1]) - 7
        guard id <= lastBlock, blockSize > 0, blockSize <= block.count,
              (1...8).contains(levels), (3...10).contains(shift) else { return false }
        let top = id >> (shift * (levels - 1))
        guard top < UInt64(raw[3]) else { return false }
        var bp = ZFSPointer(raw.span, 64 + Int(top) * 128)
        var level = levels - 1
        while true {
            if bp.hole {
                guard type == 19 else { return false }
                var data = block.mutableSpan._consumingExtracting(0..<blockSize)
                data.update(repeating: 0)
                return true
            }
            let child = level == 0 ? 0 : Int((id >> ((level - 1) * shift)) & ((1 << shift) - 1)) * 128
            guard bp.logical == (level == 0 ? blockSize : 128 << shift),
                  cache.fetch(bp, type: type, level: level, child: child,
                              on: disk, into: &block, read: read) else { return false }
            if level == 0 { return true }
            level -= 1
            bp = ZFSPointer(block.span, child)
        }
    }

    func object(_ id: UInt64, on disk: ZFSVdev, cache: inout ZFSCache, read: ZFSRead) -> Self? {
        guard type == 10, id > 0, blockSize > 0 else { return nil }
        let perBlock = UInt64(blockSize / 512)
        var buf = ZFSBuffer(repeating: 0)
        guard load(id / perBlock, on: disk, into: &buf, cache: &cache, read: read) else { return nil }
        return Self(buf.span, at: Int(id % perBlock) * 512)
    }

    static func objectSet(_ bp: ZFSPointer, kind: UInt64, on disk: ZFSVdev, read: ZFSRead) -> Self? {
        var buf = ZFSBuffer(repeating: 0)
        guard bp.logical >= 1024, disk.fetch(bp, type: 11, level: 0, into: &buf, read: read),
              buf.span.zfs64(704) == kind, let meta = Self(buf.span, at: 0), meta.type == 10
            else { return nil }
        return meta
    }
}

// ZAP scalar values (object numbers, properties, SA registrations) and
// arrays of 16-bit attribute IDs in the SA layout table. A valid miss is
// distinct from a failed read when looking up the optional bootfs.
struct ZFSValue {
    var scalar: UInt64?
    var attributes = InlineArray<256, UInt16>(repeating: 0)
    var count = 0
}

extension ZFSNode {
    private static func hash(_ key: Span<UInt8>, salt: UInt64) -> UInt64 {
        var crc = salt
        for i in 0..<key.count {
            crc ^= UInt64(key[i])
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xc96c_5795_d787_0f42) }
        }
        return crc & 0xffff_fff0_0000_0000
    }

    // A leaf stores names and values in chains of 21-byte array chunks.
    // Bound each walk by the expected byte count, even for a cyclic chain.
    private static func array(_ chunks: Span<UInt8>, first: Int, count: Int,
                              into bytes: inout InlineArray<512, UInt8>) -> Bool {
        guard count > 0, count <= bytes.count else { return false }
        var chunk = first, done = 0
        while done < count {
            let pos = chunk * 24
            guard pos <= chunks.count - 24, chunks[pos] == 251 else { return false }
            let n = min(count - done, 21)
            for i in 0..<n { bytes[done + i] = chunks[pos + i + 1] }
            done += n
            chunk = chunks.zfs16(pos + 22)
        }
        return chunk == 0xffff
    }

    private static func leaf(_ bytes: Span<UInt8>, key: Span<UInt8>, hash: UInt64) -> ZFSValue? {
        let prefix = bytes.zfs16(32), buckets = bytes.count / 32
        guard bytes.zfs64(0) == (1 << 63), bytes.zfs32(24) == 0x2ab1eaf,
              prefix <= 28, bytes.zfs64(16) == hash >> (64 - prefix) else { return nil }
        let shift = 64 - buckets.trailingZeroBitCount - prefix
        let bucket = Int(hash >> shift) & (buckets - 1)
        var entry = bytes.zfs16(48 + 2 * bucket)
        let chunks = bytes.extracting((48 + buckets * 2)..<bytes.count)
        var buf = InlineArray<512, UInt8>(repeating: 0)
        for _ in 0..<(chunks.count / 24) {
            if entry == 0xffff { return ZFSValue() }
            let start = entry * 24
            guard start <= chunks.count - 24, chunks[start] == 252 else { return nil }
            entry = chunks.zfs16(start + 2)
            guard chunks.zfs64(start + 16) == hash,
                  chunks.zfs16(start + 6) == key.count + 1 else { continue }
            guard array(chunks, first: chunks.zfs16(start + 4), count: key.count + 1, into: &buf),
                  buf[key.count] == 0 else { return nil }
            if !key.zfsEquals(buf.span.extracting(0..<key.count)) { continue }
            let width = Int(chunks[start + 1]), n = chunks.zfs16(start + 10)
            guard (width == 8 && n == 1) || (width == 2 && n <= 256),
                  array(chunks, first: chunks.zfs16(start + 8), count: width * n, into: &buf)
                else { return nil }
            if width == 8 { return ZFSValue(scalar: buf.span.zfs64(0).byteSwapped) }
            var result = ZFSValue(count: n)
            for i in 0..<n { result.attributes[i] = UInt16(buf.span.zfs16(i * 2)).byteSwapped }
            return result
        }
        return nil
    }

    func zap(_ key: Span<UInt8>, on disk: ZFSVdev, cache: inout ZFSCache, read: ZFSRead) -> ZFSValue? {
        var buf = ZFSBuffer(repeating: 0)
        guard !key.isEmpty, key.count <= 255, load(0, on: disk, into: &buf, cache: &cache, read: read) else { return nil }
        if buf.span.zfs64(0) == 0x8000_0000_0000_0003 {
            guard lastBlock == 0, buf.span.zfs64(16) == 0 else { return nil }
            if key.count < 50 {
                for start in stride(from: 64, to: blockSize, by: 64) {
                    let name = start + 14
                    if buf[name + key.count] == 0 &&
                        key.zfsEquals(buf.span.extracting(name..<(name + key.count))) {
                        return ZFSValue(scalar: buf.span.zfs64(start))
                    }
                }
            }
            return ZFSValue()
        }
        guard buf.span.zfs64(0) == 0x8000_0000_0000_0001,
              buf.span.zfs64(8) == 0x2f52ab2ab, buf.span.zfs64(88) == 0, buf.span.zfs64(96) == 0,
              blockSize.nonzeroBitCount == 1 else { return nil }
        let first = buf.span.zfs64(16), count = buf.span.zfs64(24), shift = buf.span.zfs64(32)
        guard shift <= 28 else { return nil }
        let hash = Self.hash(key, salt: buf.span.zfs64(80))
        let index = Int(hash >> (64 - shift))
        let leaf: UInt64
        if count == 0 {
            guard index < blockSize / 16 else { return nil }
            leaf = buf.span.zfs64(blockSize / 2 + index * 8)
        } else {
            let offset = UInt64(index * 8 / blockSize)
            guard offset < count, first <= lastBlock, offset <= lastBlock - first,
                  load(first + offset, on: disk, into: &buf, cache: &cache, read: read) else { return nil }
            leaf = buf.span.zfs64((index * 8) % blockSize)
        }
        guard leaf > 0, load(leaf, on: disk, into: &buf, cache: &cache, read: read) else { return nil }
        return Self.leaf(buf.span.extracting(0..<blockSize), key: key, hash: hash)
    }

    // Enumerate each hash prefix exactly once. Pointer-table aliases
    // cover contiguous runs of 2^(table bits - leaf bits) slots.
    func entries(on disk: ZFSVdev, read: ZFSRead, _ visit: (Span<UInt8>, UInt64) -> Bool) -> Bool {
        var table = ZFSBuffer(repeating: 0)
        var cache = ZFSCache()
        guard type == 20, load(0, on: disk, into: &table, cache: &cache, read: read) else { return false }
        if table.span.zfs64(0) == 0x8000_0000_0000_0003 {
            guard lastBlock == 0, table.span.zfs64(16) == 0 else { return false }
            for start in stride(from: 64, to: blockSize, by: 64) where table[start + 14] != 0 {
                var end = start + 14
                while end < start + 64 && table[end] != 0 { end += 1 }
                guard end < start + 64 else { return false }
                if !visit(table.span.extracting((start + 14)..<end), table.span.zfs64(start)) { return true }
            }
            return true
        }
        guard table.span.zfs64(0) == 0x8000_0000_0000_0001,
              table.span.zfs64(8) == 0x2f52ab2ab, table.span.zfs64(88) == 0, table.span.zfs64(96) == 0,
              blockSize.nonzeroBitCount == 1 else { return false }
        let first = table.span.zfs64(16), count = table.span.zfs64(24), shift = table.span.zfs64(32)
        let leaves = table.span.zfs64(64), entries = table.span.zfs64(72), salt = table.span.zfs64(80)
        guard shift <= 28, leaves <= 65536 else { return false }
        var leaf = ZFSBuffer(repeating: 0)
        var name = InlineArray<512, UInt8>(repeating: 0)
        var value = InlineArray<512, UInt8>(repeating: 0)
        var index = 0, previous = -1, items: UInt64 = 0, pages: UInt64 = 0
        while index < (1 << shift) {
            let id: UInt64
            if count == 0 {
                guard index < blockSize / 16 else { return false }
                id = table.span.zfs64(blockSize / 2 + index * 8)
            } else {
                let page = index * 8 / blockSize
                if previous != page {
                    guard first <= lastBlock, UInt64(page) < count, UInt64(page) <= lastBlock - first,
                          load(first + UInt64(page), on: disk, into: &table, cache: &cache, read: read)
                        else { return false }
                    previous = page
                }
                id = table.span.zfs64((index * 8) % blockSize)
            }
            guard pages < leaves, id > 0, load(id, on: disk, into: &leaf, cache: &cache, read: read),
                  leaf.span.zfs64(0) == (1 << 63), leaf.span.zfs32(24) == 0x2ab1eaf else { return false }
            pages += 1
            let prefix = leaf.span.zfs16(32)
            guard prefix <= shift, leaf.span.zfs64(16) == (UInt64(index) >> (Int(shift) - prefix))
                else { return false }
            index += 1 << (Int(shift) - prefix)
            let buckets = blockSize / 32
            let chunks = leaf.span.extracting((48 + buckets * 2)..<blockSize)
            let expected = leaf.span.zfs16(30)
            guard expected <= chunks.count / 24 else { return false }
            var seen = 0
            for bucket in 0..<buckets {
                var entry = leaf.span.zfs16(48 + 2 * bucket)
                while entry != 0xffff {
                    let start = entry * 24
                    guard start <= chunks.count - 24, seen < expected, chunks[start] == 252,
                          chunks[start + 1] == 8, chunks.zfs16(start + 10) == 1 else { return false }
                    let n = chunks.zfs16(start + 6)
                    guard n >= 2, n <= 256,
                          Self.array(chunks, first: chunks.zfs16(start + 4), count: n, into: &name),
                          name[n - 1] == 0,
                          Self.array(chunks, first: chunks.zfs16(start + 8), count: 8, into: &value)
                        else { return false }
                    let key = name.span.extracting(0..<(n - 1))
                    let hash = Self.hash(key, salt: salt)
                    let bits = 64 - buckets.trailingZeroBitCount - prefix
                    guard hash == chunks.zfs64(start + 16), hash >> (64 - prefix) == leaf.span.zfs64(16),
                          Int(hash >> bits) & (buckets - 1) == bucket else { return false }
                    seen += 1
                    if !visit(key, value.span.zfs64(0).byteSwapped) { return true }
                    entry = chunks.zfs16(start + 2)
                }
            }
            guard seen == expected else { return false }
            items += UInt64(seen)
        }
        return pages == leaves && items == entries
    }

    func value(_ key: String, on disk: ZFSVdev, cache: inout ZFSCache, read: ZFSRead) -> UInt64? {
        zap(key.utf8Span.span, on: disk, cache: &cache, read: read)?.scalar
    }
}

// A boot session repeatedly traverses the same dnode tree and ZAPs.
// Keep 16 verified metadata pages. For a large indirect block, retain
// just the 16 KiB page containing the requested child. No file contents
// enter the cache. Matching the complete pointer includes birth, checksum,
// type and level, so a new block at the same DVA cannot reuse old bytes.
struct ZFSCache {
    private struct Page {
        var key: ZFSPointer?
        var start = 0
        var stamp: UInt64 = 0
        var data = InlineArray<16384, UInt8>(repeating: 0)
    }
    private var pages = InlineArray<16, Page>(repeating: Page())
    private var clock: UInt64 = 0

    mutating func fetch(_ bp: ZFSPointer, type: UInt8, level: Int, child: Int,
                        on disk: ZFSVdev, into block: inout ZFSBuffer, read: ZFSRead) -> Bool {
        let count = level == 0 ? bp.logical : 128
        if level == 0 && (type == 19 || count > 16384) {
            return disk.fetch(bp, type: type, level: level, into: &block, read: read)
        }
        guard bp.raw[54] == type, bp.raw[55] & 31 == level, child >= 0,
              child % 128 == 0, child <= bp.logical - count, bp.logical <= block.count else { return false }
        let start = child & ~16383
        clock &+= 1
        var oldest = 0
        for i in 0..<pages.count {
            if pages[i].stamp < pages[oldest].stamp { oldest = i }
            guard pages[i].start == start, let key = pages[i].key,
                  key.raw.span.zfsEquals(bp.raw.span) else { continue }
            pages[i].stamp = clock
            for j in 0..<count { block[child + j] = pages[i].data[child - start + j] }
            return true
        }
        guard disk.fetch(bp, type: type, level: level, into: &block, read: read) else { return false }
        pages[oldest].start = start
        pages[oldest].stamp = clock
        pages[oldest].key = bp
        for j in 0..<min(16384, bp.logical - start) { pages[oldest].data[j] = block[start + j] }
        return true
    }
}
