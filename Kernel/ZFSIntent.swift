#if NATIVE_ROOT || !hasFeature(Embedded)
// A bounded OpenZFS ZIL writer for an exclusively owned, exported pool.
// Normal builds never change a record or a committed DMU block. The header
// points to a 4 KiB log block already allocated by OpenZFS. We link it
// once to an 8 KiB-per-record chain, with a zero tail. OpenZFS claims
// allocations born after the uberblock TXG when it imports the pool.
// SwiftBSD validates the chain on every open and overlays its operations
// until OpenZFS commits them. There is no DMU allocator. Only disposable
// test builds model rotation with an atomic sector replacement primitive.
private typealias ZILBlock = InlineArray<8192, UInt8>

extension Span where Element == UInt8 {
    var zfsZero: Bool {
        var i = 0
        while i <= count - 16 {
            if bytes.load(fromByteOffset: i, as: UInt128.self) != 0 { return false }
            i += 16
        }
        for j in i..<count where self[j] != 0 { return false }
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
        case data, create(Creation), remove(directory: Bool), link, rename(replacing: UInt64, into: UInt64, directory: Bool)
        case setattr(mode: UInt64, uid: UInt64, gid: UInt64)
        case setTimes(access: (UInt64, UInt64)?, modified: (UInt64, UInt64)?)
    }

    // FreeBSD sys/vnode.h masks used by OpenZFS lr_setattr_t.
    private static let ownershipMask: UInt64 = 0x0e // AT_MODE | AT_UID | AT_GID
    private static let accessMask: UInt64 = 0x100
    private static let modifiedMask: UInt64 = 0x200

    struct Attributes {
        var ownership: (mode: UInt64, uid: UInt64, gid: UInt64)?
        var access, modified: (UInt64, UInt64)?
    }

    private struct Record {
        // For namespace operations, offset identifies the directory.
        // TX_SETATTR uses end for the mask. Ownership records store mode
        // and packed IDs in offset and length. Time records use them for
        // the two seconds fields and pack nanoseconds into nameHash.
        var kind: UInt64 = 0
        var object: UInt64 = 0
        var offset: UInt64 = 0
        var length: UInt64 = 0
        var nameHash: UInt64 = 0
        var targetLength = 0
        var targetHash: UInt64 = 0
        var replaced: UInt64 = 0
        // High bit means a truncate has superseded the base size.
        var end: UInt64 = 0
        // All chains run newest to oldest. Zero ends a chain. Store
        // ordinal + 1 so no sentinel can alias the first log record.
        var byObject: UInt32 = 0
        var byReplacement: UInt32 = 0
        var byParent: UInt32 = 0
        var bySource: UInt32 = 0
        var byTarget: UInt32 = 0
        var byRange: UInt32 = 0
        var destination: UInt64 = 0
        var byDeparture: UInt32 = 0
        var directory = false
        var parent: UInt64 { kind == 8 ? destination : offset }
        var creation: Bool { kind == 1 || kind == 2 || kind == 4 }
        var removal: Bool { kind == 5 || kind == 6 }
        var nameStart: Int { creation ? 288 : removal ? 224 : 232 }
        var targetStart: Int { nameStart + Int(length) + 1 }
    }

    // Only verified metadata is retained. Never store file data, raw
    // pointers, or addresses from disk. Reserve the next slot *before*
    // touching stable storage. At EFI time the kernel frame allocator is
    // not active yet, so use its reserved boot memory. At runtime grow
    // from the private physical page budget and release it on open error.
    private struct Index {
        // Every entry occupies exactly one cache line and never crosses a
        // 4 KiB frame. Names still come from checksum-verified ZIL blocks.
        // The in-memory hash is only a filter, checked by a byte comparison.
        private typealias Packed = InlineArray<64, UInt8>
        static let stride = 64
        static let last = (1 << 21) - 1

        private static func links(_ a: UInt32, _ b: UInt32, _ c: UInt32) -> UInt64 {
            precondition(a <= last && b <= last && c <= last)
            return UInt64(a) | (UInt64(b) << 21) | (UInt64(c) << 42)
        }

        private static func pack(_ op: Record) -> Packed {
            var data = Packed(repeating: 0)
            data.put(8, op.object)
            data.put(16, op.offset)
            if op.kind >= 9 {
                // Data, truncate and setattr never use name chains.
                data.put(0, op.kind)
                data.put(24, op.length)
                data.put(32, op.end)
                data.put(40, op.nameHash) // two 32-bit nanosecond fields
                data.put(48, UInt64(op.byObject) | (UInt64(op.byRange) << 32))
            } else {
                precondition(op.length <= 255 && op.targetLength < 1024)
                let sizes = (op.length << 8) | (UInt64(op.targetLength) << 16)
                data.put(0, sizes | op.kind | (op.directory ? 1 << 32 : 0))
                data.put(24, op.destination)
                data.put(32, op.replaced)
                data.put(40, op.nameHash | (op.targetHash << 32))
                data.put(48, links(op.byObject, op.byParent, op.bySource))
                data.put(56, links(op.byReplacement, op.byTarget, op.byDeparture))
            }
            return data
        }

        private static func unpack(_ bytes: Span<UInt8>) -> Record {
            let kind = UInt64(bytes[0])
            let object = bytes.zfs64(8), offset = bytes.zfs64(16)
            if kind >= 9 {
                return Record(kind: kind, object: object, offset: offset, length: bytes.zfs64(24),
                              nameHash: bytes.zfs64(40), end: bytes.zfs64(32),
                              byObject: bytes.zfs32(48), byRange: bytes.zfs32(52))
            }
            let a = bytes.zfs64(48), b = bytes.zfs64(56), mask = UInt64(last)
            return Record(kind: kind, object: object, offset: offset, length: UInt64(bytes[1]),
                          nameHash: UInt64(bytes.zfs32(40)), targetLength: Int(bytes.zfs32(0) >> 16),
                          targetHash: UInt64(bytes.zfs32(44)), replaced: bytes.zfs64(32),
                          byObject: UInt32(a & mask), byReplacement: UInt32(b & mask),
                          byParent: UInt32((a >> 21) & mask), bySource: UInt32(a >> 42),
                          byTarget: UInt32((b >> 21) & mask), destination: bytes.zfs64(24),
                          byDeparture: UInt32(b >> 42), directory: bytes[4] != 0)
        }


        #if NATIVE_ROOT && hasFeature(Embedded)
        #if NATIVE_DISK
        private var pages = UserSpace.SharedPages()
        #endif
        var runtime = false
        mutating func trim(_ n: Int) {
            #if NATIVE_DISK
            if runtime { precondition(pages.resize((n * Self.stride + 4095) / 4096)) }
            #endif
        }
        mutating func reserve(_ index: Int) -> Bool {
            precondition(BootRecords.bytes >= ZFSIntent.replayBytes)
            let end = (index + 1) * Self.stride
            guard end <= BootRecords.bytes else { return false }
            #if NATIVE_DISK
            if runtime {
                let required = (end + 4095) / 4096
                // A ZIL appender may now run beside a private VM edit.
                // Only growth of the replay index consumes physical pages.
                return required <= pages.count || SMP.framePool { pages.resize(required) }
            }
            #endif
            return true
        }

        mutating func discard() {
            #if NATIVE_DISK
            if runtime { pages.destroy() }
            #endif
        }

        mutating func append(_ record: Record, at index: Int) {
            let offset = index * Self.stride
            let data = Self.pack(record)
            let bytes = data.span
            #if NATIVE_DISK
            if runtime {
                precondition(pages.writeChunk(at: offset, bytes: bytes))
                return
            }
            #endif
            precondition(BootRecords.write(at: offset, bytes: bytes))
        }

        subscript(_ link: UInt32) -> Record {
            let offset = (Int(link) - 1) * Self.stride, length = Self.stride
            #if NATIVE_DISK
            if runtime {
                return pages.withChunk(at: offset, count: length, Self.unpack)!
            }
            #endif
            return BootRecords.read(at: offset, count: length, Self.unpack)!
        }
        #else
        private var entries = [Packed]()
        mutating func trim(_ n: Int) { entries.removeLast(entries.count - n) }
        var runtime = false
        mutating func reserve(_ index: Int) -> Bool { true }
        mutating func discard() {}
        mutating func append(_ record: Record, at index: Int) {
            let data = Self.pack(record)
            if index == entries.count { entries.append(data) }
            else { entries[index] = data }
        }
        subscript(_ link: UInt32) -> Record { Self.unpack(entries[Int(link) - 1].span) }
        #endif
    }

    // One device request can span at most eight records and must stay
    // within a verified 16 MiB region. The blank tail is outside capacity.
    private static let batchSlots = 8
    var writeLimit: Int {
        min(Self.batchSlots, min(remaining, 2048 - count % 2048)) * ZFS.maxWriteSize
    }

    private var enabled = false
    private var headed = false
    private var head: UInt64 = 0
    private var guid0: UInt64 = 0
    private var guid1: UInt64 = 0
    private var dataset: UInt64 = 0
    private var sequence: UInt64 = 0
    private var txg: UInt64 = 0
    private var records = Index()
    private(set) var count = 0
    private(set) var capacity = 0
    private(set) var highestCreated: UInt64 = 0
    var writable: Bool { enabled && count < capacity }
    var remaining: Int { enabled ? capacity - count : 0 }

    // Reserve replay index memory as well as disk space before accepting
    // a deferred write. This does not advance the published count.
    mutating func reserveWrites(_ n: Int) -> Bool {
        n > 0 && n <= remaining && records.reserve(count + n - 1)
    }
    var reservedBytes: UInt64 { headed ? UInt64(count + 1) * 8192 : 0 }

    private typealias Heads = InlineArray<1024, UInt32>
    private var objects = Heads(repeating: 0)
    private var replacements = Heads(repeating: 0)
    private var parents = Heads(repeating: 0)
    private var departures = Heads(repeating: 0)
    private var sources = Heads(repeating: 0)
    private var targets = Heads(repeating: 0)
    private var sizes = Heads(repeating: 0)
    private var truncates = Heads(repeating: 0)
    private var ranges = InlineArray<8192, UInt32>(repeating: 0)
    private static let truncated: UInt64 = 1 << 63
    private static func bucket(_ id: UInt64) -> Int { Int(id & 1023) }
    private static func range(_ object: UInt64, _ offset: UInt64) -> Int {
        Int(((object &* 65537) ^ (offset >> 16)) & 8191)
    }

    private func latest(_ object: UInt64) -> UInt64 {
        var i = sizes[Self.bucket(object)]
        while i != 0 {
            let record = records[i]
            if record.object == object { return record.end }
            i = record.byObject
        }
        return 0
    }

    private mutating func remember(_ event: Record) {
        var op = event
        let link = UInt32(count + 1)
        let id = Self.bucket(op.object)
        if op.kind == 9 || op.kind == 10 {
            if op.kind == 9 {
                let bucket = Self.range(op.object, op.offset)
                let last = latest(op.object)
                op.end = (last & Self.truncated) | max(last & ~Self.truncated, op.offset + op.length)
                op.byRange = ranges[bucket]
                ranges[bucket] = link
            } else {
                op.end = Self.truncated | op.offset
                op.byRange = truncates[id]
                truncates[id] = link
            }
            op.byObject = sizes[id]
            sizes[id] = link
        } else {
            if op.creation { highestCreated = max(highestCreated, op.object) }
            op.byObject = objects[id]
            objects[id] = link
            if op.kind == 11 {
                records.append(op, at: count)
                count += 1
                return
            }
            let parent = Self.bucket(op.parent)
            op.byParent = parents[parent]
            parents[parent] = link
            let key = Self.bucket(op.nameHash ^ op.offset)
            op.bySource = sources[key]
            sources[key] = link
            if op.kind == 8 {
                let from = Self.bucket(op.offset)
                op.byDeparture = departures[from]
                departures[from] = link
                let target = Self.bucket(op.targetHash ^ op.destination)
                op.byTarget = targets[target]
                targets[target] = link
                if op.replaced != 0 {
                    let old = Self.bucket(op.replaced)
                    op.byReplacement = replacements[old]
                    replacements[old] = link
                }
            }
        }
        records.append(op, at: count)
        count += 1
    }

    mutating func discard() { records.discard() }

    // Match the EFI scratch reservation on every writer, including
    // offline tools. Each checked 16 MiB region holds 2048 ZIL blocks.
    // A full index fits in the boot reservation, even on larger pools.
    static let replayBytes = 128 << 20
    #if ZFS_ROTATION_TESTS
    private var bank = 0
    private var bankWidth: Int { (capacity + 2048) / 2048 }
    private var canRotate: Bool { bankWidth * 2 <= regionCount }
    private var regions = InlineArray<2048, UInt32>(repeating: 0)
    #else
    private let bank = 0
    private var regions = InlineArray<1024, UInt32>(repeating: 0)
    #endif
    private var regionCount = 0

    private mutating func include(_ slab: Int, shift: UInt64, excluding used: InlineArray<1024, Bool>,
                                  log: UInt16) {
        let count = 1 << (shift - 24)
        let grouping = max(0, Int(shift) - 28)
        for i in stride(from: count - 1, through: 0, by: -1) where !used[i] {
            if log & (1 << (i >> grouping)) != 0 { continue }
            if regionCount == regions.count { break }
            regions[regionCount] = UInt32(slab * count + i)
            regionCount += 1
        }
    }

    // The log spacemap is global, with SM2 offsets in 512-byte units.
    // Track allocations AND frees. One bit excludes one 16 MiB region
    // through msShift 28. Larger slabs conservatively group adjacent
    // regions so scratch space stays bounded even on large vdevs.
    struct LogRegions {
        private var masks = InlineArray<16384, UInt16>(repeating: 0)
        var count: Int { masks.count }
        subscript(_ slab: Int) -> UInt16 { masks[slab] }

        mutating func exclude(_ words: Span<UInt8>, msShift: UInt64, sectors: UInt64) -> Bool {
            guard (24...34).contains(msShift), words.count % 8 == 0 else { return false }
            let shift = msShift - 9
            let bitShift = max(shift - 4, 15)
            let lowMask = (UInt64(1) << shift) - 1
            var i = 0
            while i < words.count {
                let word = words.zfs64(i)
                i += 8
                if word >> 62 == 2 { continue } // SM_DEBUG
                guard word >> 62 == 3, word & 0xff_ffff == 0, i < words.count else { return false }
                let start = words.zfs64(i) & 0x7fff_ffff_ffff_ffff
                let size = ((word >> 24) & 0xf_ffff_ffff) + 1
                i += 8
                guard start < sectors, size <= sectors - start else { return false }
                let end = start + size - 1
                let first = start >> shift, last = end >> shift
                guard last < masks.count else { return false }
                for slab in first...last {
                    let lo = slab == first ? (start & lowMask) >> bitShift : 0
                    let hi = slab == last ? (end & lowMask) >> bitShift : 15
                    masks[Int(slab)] |= (UInt16.max << lo) & (UInt16.max >> (15 - hi))
                }
            }
            return true
        }
    }

    private static func exclude(_ logs: inout LogRegions, log: ZFSNode, on disk: ZFSVdev,
                                cache: inout ZFSCache, read: ZFSRead) -> Bool {
        guard log.type == 8, log.raw[4] == 7, log.bonusSize >= 24,
              log.blockSize > 0, log.lastBlock == 0 else { return false }
        let length = log.raw.span.zfs64(log.bonus + 8)
        var block = ZFSBuffer(repeating: 0)
        guard length <= UInt64(log.blockSize),
              log.load(0, on: disk, into: &block, cache: &cache, read: read) else { return false }
        return logs.exclude(block.span.extracting(0..<Int(length)), msShift: disk.msShift,
                            sectors: disk.allocationSectors)
    }

    // A populated metaslab can still contain completely untouched 16 MiB
    // regions. Decode only one-word space map entries, in ashift units
    // relative to that metaslab. Exclude both allocations and frees, even
    // when their net contribution is zero. Reject an inconsistent total.
    private static func touchedRegions(_ words: Span<UInt8>, msShift: UInt64, ashift: Int,
                             allocated: UInt64) -> InlineArray<1024, Bool>? {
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
        return touched
    }

    static func unusedRegion(_ words: Span<UInt8>, msShift: UInt64, ashift: Int,
                             allocated: UInt64) -> UInt64? {
        guard let touched = touchedRegions(words, msShift: msShift, ashift: ashift, allocated: allocated)
            else { return nil }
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
    private mutating func pristine(_ mos: ZFSNode, on disk: ZFSVdev, cache: inout ZFSCache,
                                 read: ZFSRead) -> Bool {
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
              maps.load(0, on: disk, into: &buf, cache: &cache, read: read) else { return false }
        let shift = disk.msShift - 9
        let slabs = disk.allocationSectors >> shift
        var logs = LogRegions()
        guard slabs >= 2, slabs <= UInt64(maps.blockSize / 8), slabs <= logs.count else { return false }
        let headSlab = Int(head >> shift)
        guard zap.load(0, on: disk, into: &buf, cache: &cache, read: read) else { return false }
        for i in stride(from: 64, to: zap.blockSize, by: 64) where buf[i + 14] != 0 {
            guard let log = mos.object(buf.span.zfs64(i), on: disk, cache: &cache, read: read),
                  Self.exclude(&logs, log: log, on: disk, cache: &cache, read: read) else { return false }
        }
        guard maps.load(0, on: disk, into: &buf, cache: &cache, read: read) else { return false }
        let order = stride(from: Int(slabs) - 1, through: 1, by: -1)
        // Existing chains start at the *start* of the highest empty
        // metaslab. Keep this deterministic prefix for older disks.
        let parts = 1 << (disk.msShift - 24)
        for i in order where i != headSlab && logs[i] == 0 && buf.span.zfs64(i * 8) == 0 {
            for part in 0..<parts {
                if regionCount == regions.count { return true }
                regions[regionCount] = UInt32(i * parts + part)
                regionCount += 1
            }
        }
        // Older images use only whole pristine slabs if any exist.
        // Otherwise they start with partial slabs having no logged
        // extents. Keep both possible prefixes in exactly that order
        // before considering any slab touched by the log spacemap.
        let whole = regionCount
        var words = ZFSBuffer(repeating: 0)
        for pass in 0..<2 {
            let logged = pass == 1
            for i in order where i != headSlab && (logs[i] != 0) == logged {
                if logs[i] == .max { continue }
                let id = buf.span.zfs64(i * 8)
                let touched: InlineArray<1024, Bool>
                if id == 0 {
                    if !logged { continue } // Already included above.
                    touched = InlineArray(repeating: false)
                } else {
                    guard let map = mos.object(id, on: disk, cache: &cache, read: read) else { return false }
                    guard map.type == 8, map.raw[4] == 7, map.bonusSize >= 24 else {
                        if !logged && whole == 0 { return false }
                        continue
                    }
                    let length = map.raw.span.zfs64(map.bonus + 8)
                    if map.lastBlock != 0 || length == 0 || length > map.blockSize { continue }
                    guard map.load(0, on: disk, into: &words, cache: &cache, read: read) else { return false }
                    guard let decoded = Self.touchedRegions(words.span.extracting(0..<Int(length)),
                                                           msShift: disk.msShift, ashift: disk.ashift,
                                                           allocated: map.raw.span.zfs64(map.bonus + 16))
                        else { continue }
                    touched = decoded
                }
                include(i, shift: disk.msShift, excluding: touched, log: logs[i])
                if regionCount == regions.count { return true }
            }
        }
        return regionCount > 0
    }

    mutating func open(_ root: ZFSPointer, dataset id: UInt64, mos: ZFSNode, meta: ZFSNode,
                       used: UInt64, runtime: Bool,
                       on disk: ZFSVdev, cache: inout ZFSCache, read: ZFSRead) -> Bool {
        var objectSet = ZFSBuffer(repeating: 0)
        guard disk.fetch(root, type: 11, level: 0, into: &objectSet, read: read) else { return false }
        do {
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
        }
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
        guard pristine(mos, on: disk, cache: &cache, read: read) else { return empty }
        // Reserve a blank successor, and leave at least two bytes free
        // for each byte claimed when OpenZFS replays the pending data.
        let total = ((disk.allocationSectors * 512) >> disk.msShift) << disk.msShift
        guard used < total, total - used >= 6 * 8192 else { return empty }
        let slots = min(Self.replayBytes / Index.stride, Index.last + 1)
        capacity = min(min(slots, regionCount * 2048), Int((total - used) / (3 * 8192))) - 1
        guard sequence < UInt64.max - UInt64(capacity + 1) else { return empty }
        records.runtime = runtime
        enabled = disk.clean
        if empty {
            // Refuse to initialize a new chain over stale log data. A
            // zeroed head with surviving records is not a clean log.
            return checkTail(from: 0, scratch: &objectSet, read: read)
        }
        #if ZFS_ROTATION_TESTS
        // Never follow an arbitrary next-block pointer from disk.
        if canRotate && buf.span.zfs64(16) == sector(0, bank: bankWidth) - 8192 {
            bank = bankWidth
        }
        #endif
        guard valid(-1, block: &buf), buf.span.zfs64(136) == 184 else { return false }
        headed = true
        // After eight validated records, reuse the object-set buffer for
        // 64 KiB reads. Stop at each verified 16 MiB region boundary.
        // Consecutive regions may be far apart on the device.
        var cursor = 0, batchBytes = 0
        while count <= capacity {
            if count < 8 {
                guard load(count, into: &buf, read: read) else { return false }
            } else {
                if cursor == batchBytes {
                    let slots = min(8, min(2048 - count % 2048, capacity + 1 - count))
                    batchBytes = slots * 8192
                    cursor = 0
                    var batch = objectSet.mutableSpan._consumingExtracting(0..<batchBytes)
                    guard read(sector(count), &batch), batch.count == batchBytes else { return false }
                }
                for i in 0..<8192 { buf[i] = objectSet[cursor + i] }
                cursor += 8192
            }
            if buf.span.zfsZero {
                return checkTail(from: count + 1, scratch: &objectSet, read: read)
            }
            guard count < capacity, records.reserve(count), valid(count, block: &buf),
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
                    guard let id = resolve(event.destination, name: target, meta: meta, on: disk,
                                           cache: &cache, read: read), id != original else { return false }
                    let created = creation(original)
                    if created != 0 {
                        event.directory = records[created].kind == 2
                    } else {
                        guard let old = meta.object(original, on: disk, cache: &cache, read: read),
                              old.type == 19 || old.type == 20 else { return false }
                        event.directory = old.type == 20
                    }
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
    private func sector(_ index: Int, bank: Int? = nil) -> UInt64 {
        if index < 0 { return 8192 + head }
        return 8192 + (UInt64(regions[(bank ?? self.bank) + index / 2048]) << 15) + UInt64(index % 2048) * 16
    }

    private func load(_ index: Int, into buf: inout ZILBlock, bank: Int? = nil, read: ZFSRead) -> Bool {
        var bytes = buf.mutableSpan._consumingExtracting(0..<(index < 0 ? 4096 : 8192))
        return read(sector(index, bank: bank), &bytes) && bytes.count == (index < 0 ? 4096 : 8192)
    }

    // One interrupted device request can persist blocks out of order.
    // Never join a new prefix to a surviving suffix beyond a blank gap.
    // Inspect the entire possible suffix, even if the next slot is blank.
    private mutating func checkTail(from start: Int, scratch: inout ZFSBuffer, read: ZFSRead) -> Bool {
        var i = start
        let end = min(count + Self.batchSlots, capacity + 1)
        while i < end {
            let slots = min(end - i, 2048 - i % 2048)
            do {
                var bytes = scratch.mutableSpan._consumingExtracting(0..<(slots * 8192))
                guard read(sector(i), &bytes), bytes.count == slots * 8192 else { return false }
            }
            for j in 0..<slots {
                let slot = scratch.span.extracting((j * 8192)..<((j + 1) * 8192))
                if !slot.zfsZero {
                    enabled = false
                    let first = slot.zfs64(104), second = slot.zfs64(112)
                    if first == guid0 || second == guid1 { return false }
                }
            }
            i += slots
        }
        return true
    }

    private func verifier(_ index: Int, at offset: Int, in buf: inout ZILBlock) {
        buf.put(offset, guid0)
        buf.put(offset + 8, guid1)
        buf.put(offset + 16, dataset)
        buf.put(offset + 24, sequence + UInt64(index + 1))
    }

    private func link(_ index: Int, into buf: inout ZILBlock, bank: Int? = nil) {
        buf.put(8, 16)
        buf.put(16, sector(index + 1, bank: bank) - 8192)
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

    private func valid(_ index: Int, block: inout ZILBlock, bank: Int? = nil) -> Bool {
        let used = block.span.zfs64(136)
        guard used >= 184, used <= (index < 0 ? 4096 : 8192),
              block.span.extracting(Int(used)..<8192).zfsZero else { return false }
        var expected = ZILBlock(repeating: 0)
        link(index, into: &expected, bank: bank)
        expected.put(136, used)
        for i in 152..<184 { expected[i] = block[i] }
        seal(index, block: &block)
        return block.span.extracting(0..<184).zfsEquals(expected.span.extracting(0..<184))
    }

    // Decode runs both before an append reaches the device and during
    // recovery. Require well-formed UTF-8 for every new directory entry.
    // Existing raw names on utf8only=off pools may still be moved or
    // removed. Symlink contents are uninterpreted path bytes.
    private static func nameEnd(_ data: Span<UInt8>, start: Int, limit: Int, newName: Bool) -> Int? {
        var i = start
        while i < limit && data[i] != 0 && data[i] != 47 { i += 1 }
        guard i > start, i - start <= 255, i < limit, data[i] == 0 else { return nil }
        let name = data.extracting(start..<i)
        if name.zfsEquals(".".utf8Span.span) || name.zfsEquals("..".utf8Span.span) { return nil }
        if newName, (try? UTF8Span(validating: name)) == nil { return nil }
        return i
    }

    private func decode(_ index: Int, _ data: Span<UInt8>) -> Record? {
        let used = data.zfs64(136), kind = data.zfs64(184)
        guard used >= 232, data.zfs64(192) == used - 184, data.zfs64(200) == txg,
              data.zfs64(208) == UInt64(index + 1), data.zfs64(216) > 0 else { return nil }
        let a = data.zfs64(216), b = data.zfs64(224), n = data.zfs64(232)
        if kind == 11 {
            // Fixed lr_setattr_t only. No FUID domains or extended payload.
            guard used == 296 else { return nil }
            if b == Self.ownershipMask {
                let uid = data.zfs64(240), gid = data.zfs64(248)
                guard n <= 0o1777, uid < UInt32.max, gid < UInt32.max,
                      data.extracting(256..<296).zfsZero else { return nil }
                return Record(kind: kind, object: a, offset: n, length: uid | (gid << 32), end: b)
            }
            let atime = data.zfs64(264), an = data.zfs64(272)
            let mtime = data.zfs64(280), mn = data.zfs64(288)
            guard b != 0, b & ~(Self.accessMask | Self.modifiedMask) == 0,
                  data.extracting(232..<264).zfsZero, an < 1_000_000_000, mn < 1_000_000_000,
                  b & Self.accessMask != 0 || (atime == 0 && an == 0),
                  b & Self.modifiedMask != 0 || (mtime == 0 && mn == 0) else { return nil }
            return Record(kind: kind, object: a, offset: atime, length: mtime,
                          nameHash: an | (mn << 32), end: b)
        }
        if kind == 1 || kind == 2 || kind == 4 || kind == 5 || kind == 6 || kind == 7 || kind == 8 {
            var event = Record(kind: kind, offset: a)
            if kind == 7 {
                guard b > 1, b < 1 << 48 else { return nil }
                event.object = b
            }
            if event.creation {
                let type: UInt64 = kind == 1 ? 0o100000 : kind == 2 ? 0o040000 : 0o120000
                guard b > 1, b < 1 << 48, n & ~0o1777 == type,
                      data.zfs64(240) < UInt32.max, data.zfs64(248) < UInt32.max,
                      data.zfs64(256) == txg, data.zfs64(272) == 0, data.zfs64(280) == 0 else { return nil }
                event.object = b
            }
            let start = event.nameStart
            guard let end = Self.nameEnd(data, start: start, limit: Int(used), newName: event.creation || kind == 7)
                else { return nil }
            event.length = UInt64(end - start)
            event.nameHash = Self.key(data.extracting(start..<end))
            var last = end
            if kind == 4 {
                var tail = end + 1
                while tail < Int(used) && data[tail] != 0 { tail += 1 }
                event.targetLength = tail - (end + 1)
                guard event.targetLength > 0 && event.targetLength < 1024 else { return nil }
                last = tail
            }
            if kind == 8 {
                guard b > 0, b < 1 << 48,
                      let tail = Self.nameEnd(data, start: end + 1, limit: Int(used), newName: true)
                    else { return nil }
                event.destination = b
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
            guard n > 0, n <= ZFS.maxWriteSize, n <= UInt64(Int64.max) - b,
                  used == 376 + ((n + 7) & ~7), data.extracting(240..<376).zfsZero else { return nil }
        } else if kind != 10 || used != 240 || n != 0 { return nil }
        return Record(kind: kind, object: a, offset: b, length: n)
    }

    private mutating func prepare(_ disk: ZFSVdev, read: ZFSRead) -> Bool {
        enabled = false
        guard disk.stillExported(read: read) else { return false }
        if !headed { return true }
        var previous = ZILBlock(repeating: 0)
        #if ZFS_ROTATION_TESTS
        if count > 0 {
            guard load(-1, into: &previous, read: read), valid(-1, block: &previous),
                  previous.span.zfs64(136) == 184 else { return false }
        }
        #endif
        return load(count - 1, into: &previous, read: read) && valid(count - 1, block: &previous)
    }

    private mutating func startLog(read: ZFSRead, write: (UInt64, Span<UInt8>) -> Bool,
                                   flush: () -> Bool) -> Bool {
        if headed { return true }
        var first = ZILBlock(repeating: 0)
        first.put(136, 184)
        link(-1, into: &first)
        seal(-1, block: &first)
        var buf = ZILBlock(repeating: 0)
        guard load(0, into: &buf, read: read), buf.span.zfsZero,
              load(-1, into: &buf, read: read), buf.span.zfsZero,
              write(sector(-1), first.span.extracting(0..<4096)), flush(),
              load(-1, into: &buf, read: read), buf.span.zfsEquals(first.span) else { return false }
        headed = true
        return true
    }

    private static func dataRecord(_ object: UInt64, at offset: UInt64, bytes: Span<UInt8>,
                                   into block: inout ZILBlock) {
        let n = UInt64(bytes.count)
        block.put(136, n == 0 ? 240 : 376 + ((n + 7) & ~7))
        block.put(184, n == 0 ? 10 : 9)
        block.put(216, object)
        block.put(224, offset)
        block.put(232, n)
        var target = block.mutableSpan
        var output = target.mutableBytes
        let input = bytes.bytes
        var i = 0
        while i <= bytes.count - 16 {
            output.storeBytes(of: input.load(fromByteOffset: i, as: UInt128.self),
                              toByteOffset: 376 + i, as: UInt128.self)
            i += 16
        }
        for j in i..<bytes.count { block[376 + j] = bytes[j] }
    }

    private func header(_ index: Int, into block: inout ZILBlock) {
        block.put(192, block.span.zfs64(136) - 184)
        block.put(200, txg)
        block.put(208, UInt64(index + 1))
    }

    mutating func appendWrites(_ object: UInt64, on disk: ZFSVdev, at offset: UInt64,
                               bytes: Span<UInt8>, read: ZFSRead,
                               write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard !bytes.isEmpty, bytes.count <= writeLimit, object > 0,
              offset <= UInt64(Int64.max) - UInt64(bytes.count) else { return false }
        if bytes.count <= ZFS.maxWriteSize {
            return append(object, on: disk, at: offset, bytes: bytes, read: read,
                          write: write, flush: flush)
        }
        return batch(object, on: disk, at: offset, bytes: bytes, read: read, write: write, flush: flush)
    }

    // Preserve one immediate TX_WRITE and one checksum per 8 KiB block.
    // The old chain already points at this blank tail. An interruption can
    // expose only a verified prefix to OpenZFS, which stops at the first
    // invalid block. No separate data blocks need claiming or cleanup.
    private mutating func batch(_ object: UInt64, on disk: ZFSVdev, at offset: UInt64,
                                bytes: Span<UInt8>, read: ZFSRead,
                                write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        let slots = 1 + (bytes.count - 1) / ZFS.maxWriteSize
        let length = slots * 8192
        guard slots <= remaining, records.reserve(count + slots - 1) else { return false }
        var events = InlineArray<8, Record>(repeating: Record())
        var payload = InlineArray<65536, UInt8>(repeating: 0)
        for i in 0..<slots {
            let start = i * ZFS.maxWriteSize
            let end = min(start + ZFS.maxWriteSize, bytes.count)
            var block = ZILBlock(repeating: 0)
            Self.dataRecord(object, at: offset + UInt64(start), bytes: bytes.extracting(start..<end),
                            into: &block)
            let index = count + i
            header(index, into: &block)
            guard let event = decode(index, block.span) else { return false }
            events[i] = event
            link(index, into: &block)
            seal(index, block: &block)
            var target = payload.mutableSpan
            var output = target.mutableBytes
            let input = block.span.bytes
            for j in stride(from: 0, to: 8192, by: 16) {
                output.storeBytes(of: input.load(fromByteOffset: j, as: UInt128.self),
                                  toByteOffset: i * 8192 + j, as: UInt128.self)
            }
        }

        guard commit(disk, slots: slots, payload: payload.span.extracting(0..<length),
                     read: read, write: write, flush: flush) else { return false }
        // No fallible operations past this point. Publish the entire batch
        // only after its barrier and exact byte-for-byte verification.
        for i in 0..<slots { remember(events[i]) }
        enabled = true
        return true
    }

    // Metadata, short writes and full batches use identical checks. Only
    // contiguous log slots in one region may share a validation request.
    @inline(never)
    private mutating func commit(_ disk: ZFSVdev, slots: Int, payload: Span<UInt8>,
                                 read: ZFSRead, write: (UInt64, Span<UInt8>) -> Bool,
                                 flush: () -> Bool) -> Bool {
        let length = slots * 8192
        precondition(slots > 0 && slots <= Self.batchSlots && length == payload.count)
        let start = sector(count)
        // One eight-record batch plus its predecessor and successor.
        // No change to the number of records exposed by a torn write.
        var check = InlineArray<81920, UInt8>(repeating: 0)
        // Include both neighbours when the complete validation window
        // fits in one request in this region. Keep the predecessor check
        // independent of the all-zero check over the targets and successor.
        #if ZFS_ROTATION_TESTS
        let adjacent = false
        #else
        let adjacent = headed && count % 2048 > 0 && count % 2048 + slots < 2048
        #endif
        if adjacent {
            enabled = false
            let window = length + 16384
            var target = check.mutableSpan._consumingExtracting(0..<window)
            guard disk.validationWindow(start - 16, into: &target, read: read),
                  target.count == window, target.span.extracting(8192..<window).zfsZero else { return false }
            var previous = ZILBlock(repeating: 0)
            for i in 0..<8192 { previous[i] = target[i] }
            guard valid(count - 1, block: &previous) else { return false }
        } else {
            guard prepare(disk, read: read) else { return false }
            var target = check.mutableSpan._consumingExtracting(0..<length)
            var tail = ZILBlock(repeating: 0)
            guard read(start, &target), target.count == length, target.span.zfsZero,
                  load(count + slots, into: &tail, read: read), tail.span.zfsZero else { return false }
        }
        guard startLog(read: read, write: write, flush: flush),
              write(start, payload), flush() else { return false }
        var target = check.mutableSpan._consumingExtracting(0..<length)
        return read(start, &target) && target.span.zfsEquals(payload)
    }

    mutating func append(_ object: UInt64, on disk: ZFSVdev, at offset: UInt64, bytes: Span<UInt8>,
                         operation: Operation = .data, target: Span<UInt8> = Span(),
                         read: ZFSRead, write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        guard writable, object > 0, bytes.count <= ZFS.maxWriteSize else { return false }
        let n = UInt64(bytes.count)
        var block = ZILBlock(repeating: 0)
        switch operation {
        case let .setattr(mode, uid, gid):
            block.put(136, 296)
            block.put(184, 11)
            block.put(216, object)
            block.put(224, Self.ownershipMask)
            block.put(232, mode)
            block.put(240, uid)
            block.put(248, gid)
        case let .setTimes(access, modified):
            block.put(136, 296)
            block.put(184, 11)
            block.put(216, object)
            var mask: UInt64 = 0
            if let access {
                mask |= Self.accessMask
                block.put(264, access.0)
                block.put(272, access.1)
            }
            if let modified {
                mask |= Self.modifiedMask
                block.put(280, modified.0)
                block.put(288, modified.1)
            }
            block.put(224, mask)
        case .link:
            guard n > 0 && n <= 255 else { return false }
            block.put(136, 232 + ((n + 8) & ~7))
            block.put(184, 7)
            block.put(216, offset)
            block.put(224, object)
            for i in 0..<bytes.count { block[232 + i] = bytes[i] }
        case let .rename(_, destination, _):
            guard n > 0 && n <= 255 && !target.isEmpty && target.count <= 255 else { return false }
            block.put(136, 232 + ((n + UInt64(target.count) + 9) & ~7))
            block.put(184, 8)
            block.put(216, offset)
            block.put(224, destination)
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
            if create.mode & 0o170000 == 0o120000 {
                guard !target.isEmpty, target.count < 1024 else { return false }
                for i in 0..<target.count {
                    if target[i] == 0 { return false }
                    block[289 + bytes.count + i] = target[i]
                }
                block.put(136, 288 + ((n + UInt64(target.count) + 9) & ~7))
                block.put(184, 4)
            } else {
                block.put(136, 288 + ((n + 8) & ~7))
                block.put(184, create.mode & 0o040000 != 0 ? 2 : 1)
            }
            block.put(216, offset)
            block.put(224, object)
            block.put(232, create.mode)
            block.put(240, create.uid)
            block.put(248, create.gid)
            block.put(256, txg)
            block.put(264, create.time)
            for i in 0..<bytes.count { block[288 + i] = bytes[i] }
        case .data:
            Self.dataRecord(object, at: offset, bytes: bytes, into: &block)
        }
        header(count, into: &block)
        guard var event = decode(count, block.span), records.reserve(count) else { return false }
        event.object = object
        if case let .rename(replacing, _, directory) = operation {
            event.replaced = replacing
            event.directory = directory
        }
        link(count, into: &block)
        seal(count, block: &block)
        guard commit(disk, slots: 1, payload: block.span, read: read, write: write,
                     flush: flush) else { return false }
        remember(event)
        enabled = true
        return true
    }

    // No changes to live data until the caller's atomic head replacement.
    #if ZFS_ROTATION_TESTS
    private typealias Drops = InlineArray<32768, UInt64>

    // Keep all namespace and attribute operations, partial overlaps and
    // truncates. A hash collision just misses an opportunity to drop data.
    private func obsolete(_ drops: inout Drops) -> Int {
        var writes = InlineArray<8192, UInt32>(repeating: 0)
        var truncations = Heads(repeating: 0)
        var removed = Heads(repeating: 0)
        var n = 0
        for i in stride(from: count - 1, through: 0, by: -1) {
            let op = records[UInt32(i + 1)]
            let bucket = Self.bucket(op.object)
            if op.kind == 10 { truncations[bucket] = UInt32(i + 1) }
            if op.kind == 5 || op.replaced != 0 {
                let id = op.kind == 5 ? op.object : op.replaced
                if created(id) && links(id, base: 1) == 0 {
                    removed[Self.bucket(id)] = UInt32(i + 1)
                }
            }
            if op.kind != 9 { continue }
            var skip = false
            if removed[bucket] != 0 {
                let gone = records[removed[bucket]]
                skip = (gone.kind == 5 && gone.object == op.object) || gone.replaced == op.object
            }
            if truncations[bucket] != 0 {
                let later = records[truncations[bucket]]
                if later.object == op.object && later.offset <= op.offset { skip = true }
            }
            let slot = Int((op.object &* 65537 ^ (op.offset >> 9)) & 8191)
            if writes[slot] != 0 {
                let later = records[writes[slot]]
                if later.object == op.object && later.offset <= op.offset &&
                    later.offset + later.length >= op.offset + op.length { skip = true }
            }
            if skip {
                drops[i >> 6] |= 1 << (i & 63)
                n += 1
            } else { writes[slot] = UInt32(i + 1) }
        }
        return n
    }

    private mutating func rebuild(_ drops: borrowing Drops) {
        let previous = count
        count = 0
        objects = Heads(repeating: 0)
        replacements = Heads(repeating: 0)
        sources = Heads(repeating: 0)
        targets = Heads(repeating: 0)
        parents = Heads(repeating: 0)
        departures = Heads(repeating: 0)
        sizes = Heads(repeating: 0)
        truncates = Heads(repeating: 0)
        ranges = InlineArray<8192, UInt32>(repeating: 0)
        // The output cursor never advances past unread entries.
        for i in 0..<previous where drops[i >> 6] & (1 << (i & 63)) == 0 {
            let entry = records[UInt32(i + 1)]
            remember(entry)
        }
        records.trim(count)
    }

    // The terminal slot is reserved and always blank in the active chain.
    // If a power loss reorders writes to the inactive bank, its first
    // blank slot may precede surviving records. Record a durable upper
    // bound before touching the bank, even when growing a shorter chain.
    // A damaged marker disables reuse. It never links into the live ZIL.
    private func marker(_ end: Int, bank target: Int, on disk: ZFSVdev) -> ZILBlock {
        var block = ZILBlock(repeating: 0)
        block.put(0, 0x5357_4654_5a49_4c01)
        block.put(8, UInt64(end))
        block.put(16, sector(0, bank: target))
        block.put(24, sector(capacity, bank: target))
        block.put(32, UInt64(capacity))
        block.put(40, txg)
        block.put(48, disk.poolGUID)
        block.put(56, disk.diskGUID)
        block.put(64, head)
        verifier(-1, at: 72, in: &block)
        seal(capacity, block: &block)
        return block
    }

    private func inspectBank(_ target: Int, on disk: ZFSVdev, read: ZFSRead) -> Int? {
        var block = ZILBlock(repeating: 0)
        guard load(capacity, into: &block, bank: target, read: read) else { return nil }
        let interrupted = !block.span.zfsZero
        var bound = capacity
        if interrupted {
            let end = block.span.zfs64(8)
            guard end > 0, end <= capacity else { return nil }
            bound = Int(end)
            let expected = marker(bound, bank: target, on: disk)
            guard block.span.zfsEquals(expected.span) else { return nil }
        }
        for i in 0..<bound {
            guard load(i, into: &block, bank: target, read: read) else { return nil }
            if block.span.zfsZero {
                if interrupted { continue }
                return i
            }
            guard valid(i, block: &block, bank: target), decode(i, block.span) != nil else { return nil }
        }
        return bound
    }

    private func setMarker(_ end: Int, bank target: Int, on disk: ZFSVdev, read: ZFSRead,
                           write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool) -> Bool {
        let expected = end == 0 ? ZILBlock(repeating: 0) : marker(end, bank: target, on: disk)
        var actual = ZILBlock(repeating: 0)
        return write(sector(capacity, bank: target), expected.span) && flush() &&
            load(capacity, into: &actual, bank: target, read: read) && actual.span.zfsEquals(expected.span)
    }

    mutating func rotate(on disk: ZFSVdev, read: ZFSRead,
                         write: (UInt64, Span<UInt8>) -> Bool, flush: () -> Bool,
                         replaceHead: (UInt64, Span<UInt8>) -> Bool) -> Bool {
        guard headed && enabled && count > 0 && canRotate else { return false }
        var drops = Drops(repeating: 0)
        let removed = obsolete(&drops)
        if removed == 0 { return true }
        enabled = false
        let retained = count - removed
        let target = bank == 0 ? bankWidth : 0
        var before = ZILBlock(repeating: 0)
        guard disk.stillExported(read: read),
              load(-1, into: &before, read: read),
              valid(-1, block: &before), before.span.zfs64(136) == 184,
              let old = inspectBank(target, on: disk, read: read),
              setMarker(max(old, retained), bank: target, on: disk, read: read, write: write, flush: flush)
            else { return false }

        var input = ZILBlock(repeating: 0)
        var other = ZILBlock(repeating: 0)
        // Erase the retired suffix backwards. The live chain never
        // references any of these blocks.
        if old > retained {
            for i in stride(from: old - 1, through: retained, by: -1) {
                guard write(sector(i, bank: target), input.span) else { return false }
            }
        }
        for pass in 0..<2 {
            var output = 0
            for i in 0..<count {
                guard load(i, into: &input, read: read), valid(i, block: &input) else { return false }
                if drops[i >> 6] & (1 << (i & 63)) != 0 { continue }
                header(output, into: &input)
                link(output, into: &input, bank: target)
                seal(output, block: &input)
                guard load(output, into: &other, bank: target, read: read) else { return false }
                if pass == 1 {
                    guard other.span.zfsEquals(input.span) else { return false }
                } else {
                    guard (output < old || other.span.zfsZero),
                          write(sector(output, bank: target), input.span) else { return false }
                }
                output += 1
            }
            if pass == 0 && !flush() { return false }
        }
        let end = min(capacity, max(old, retained + Self.batchSlots))
        for i in retained..<end {
            guard load(i, into: &other, bank: target, read: read), other.span.zfsZero else { return false }
        }
        guard setMarker(0, bank: target, on: disk, read: read, write: write, flush: flush),
              disk.stillExported(read: read),
              load(-1, into: &other, read: read), other.span.extracting(0..<4096).zfsEquals(before.span.extracting(0..<4096)),
              load(count, into: &other, read: read), other.span.zfsZero else { return false }
        var first = ZILBlock(repeating: 0)
        first.put(136, 184)
        link(-1, into: &first, bank: target)
        seal(-1, block: &first)
        other = ZILBlock(repeating: 0)
        guard replaceHead(sector(-1), first.span.extracting(0..<512)), flush(),
              load(-1, into: &other, read: read), other.span.zfsEquals(first.span) else { return false }
        bank = target
        rebuild(drops)
        enabled = true
        return true
    }
    #endif

    func size(_ object: UInt64, base: UInt64) -> UInt64 {
        sizeOverride(object, base: base) ?? base
    }

    // A write into a hole can leave the length unchanged. Preserve the
    // distinction between that case and a fully committed payload.
    func sizeOverride(_ object: UInt64, base: UInt64) -> UInt64? {
        let end = latest(object)
        guard end != 0 else { return nil }
        return end & Self.truncated != 0 ? end & ~Self.truncated : max(end, base)
    }

    // A write can straddle at most two 64 KiB ranges. Merge the chains
    // for this and the previous range with the object's truncates. Newest
    // wins, including zeroed bytes. A page read need not scan a large
    // SQLite file's full history or fetch superseded log blocks.
    func overlay(_ object: UInt64, offset: UInt64, count n: Int, into bytes: inout MutableSpan<UInt8>,
                 read: ZFSRead) -> Bool {
        guard n >= 0, n <= bytes.count, offset <= UInt64(Int64.max) - UInt64(n) else { return false }
        if sizes[Self.bucket(object)] == 0 { return true }
        let end = offset + UInt64(n)
        var block = ZILBlock(repeating: 0)
        var start = offset
        while start < end {
            let limit = min(end, (start | 65535) + 1)
            var a = ranges[Self.range(object, start)]
            var b: UInt32 = start < 65536 ? 0 : ranges[Self.range(object, start - 65536)]
            var c = truncates[Self.bucket(object)]
            var covered = InlineArray<1024, UInt64>(repeating: 0)
            var remaining = Int(limit - start)
            while remaining > 0 {
                let link = max(max(a, b), c)
                if link == 0 { break }
                let op = records[link]
                if link == a { a = op.byRange }
                else if link == b { b = op.byRange }
                else { c = op.byRange }
                if op.object != object { continue }
                let low = max(start, op.offset)
                let high = op.kind == 10 ? limit : min(limit, op.offset + op.length)
                if low >= high { continue }
                var verified = false
                var pos = low
                while pos < high {
                    let i = Int(pos - start), bit = i & 63
                    let width = min(64 - bit, Int(high - pos))
                    let mask = (UInt64.max >> (64 - width)) << bit
                    let needed = mask & ~covered[i / 64]
                    defer { pos += UInt64(width) }
                    if needed == 0 { continue }
                    if !verified {
                        let index = Int(link) - 1
                        guard load(index, into: &block, read: read), valid(index, block: &block) else { return false }
                        verified = true
                    }
                    let dst = Int(pos - offset)
                    // Consume a complete, uncovered bitmap word in one
                    // pass. Keep unaligned edges and overlapping writes
                    // on the checked per-byte path.
                    if needed == .max {
                        var raw = bytes.mutableBytes
                        for j in stride(from: 0, to: 64, by: 16) {
                            let value: UInt128 = op.kind == 10 ? 0 :
                                block.span.bytes.load(fromByteOffset: 376 + Int(pos - op.offset) + j, as: UInt128.self)
                            raw.storeBytes(of: value, toByteOffset: dst + j, as: UInt128.self)
                        }
                    } else {
                        for j in 0..<width where needed & (1 << (bit + j)) != 0 {
                            bytes[dst + j] = op.kind == 10 ? 0 : block[376 + Int(pos - op.offset) + j]
                        }
                    }
                    covered[i / 64] |= mask
                    remaining -= needed.nonzeroBitCount
                }
            }
            start = limit
        }
        return true
    }

    private func creation(_ object: UInt64) -> UInt32 {
        var i = objects[Self.bucket(object)]
        while i != 0 {
            let op = records[i]
            if op.object == object && op.creation { return i }
            i = op.byObject
        }
        return 0
    }

    func created(_ object: UInt64) -> Bool { creation(object) != 0 }

    // Newest value wins independently for each masked field. An omitted
    // timestamp must not undo an earlier transaction for the same object.
    func attributes(_ object: UInt64) -> Attributes {
        var result = Attributes()
        var i = objects[Self.bucket(object)]
        while i != 0 {
            let op = records[i]
            i = op.byObject
            guard op.object == object else { continue }
            if op.creation { break }
            guard op.kind == 11 else { continue }
            if op.end == Self.ownershipMask && result.ownership == nil {
                result.ownership = (op.offset, op.length & 0xffff_ffff, op.length >> 32)
            }
            if op.end & Self.accessMask != 0 && result.access == nil {
                result.access = (op.offset, op.nameHash & 0xffff_ffff)
            }
            if op.end & Self.modifiedMask != 0 && result.modified == nil {
                result.modified = (op.length, op.nameHash >> 32)
            }
            if result.ownership != nil && result.access != nil && result.modified != nil { break }
        }
        return result
    }

    func linkSize(_ object: UInt64) -> UInt64 {
        let i = creation(object)
        return i == 0 ? 0 : UInt64(records[i].targetLength)
    }

    func readLink(_ object: UInt64, into output: inout MutableSpan<UInt8>, read: ZFSRead) -> Int? {
        let i = creation(object)
        guard i != 0 else { return nil }
        let op = records[i]
        let index = Int(i) - 1
        var block = ZILBlock(repeating: 0)
        guard op.kind == 4, load(index, into: &block, read: read), valid(index, block: &block) else { return nil }
        let length = min(output.count, op.targetLength)
        for j in 0..<length { output[j] = block[op.targetStart + j] }
        return length
    }

    // Track object references separately from directory names. Removing
    // or renaming one hard link must not hide aliases of the same object.
    func links(_ object: UInt64, base: UInt64) -> UInt64 {
        var delta = 0
        var i = objects[Self.bucket(object)]
        while i != 0 {
            let op = records[i]
            if op.object == object {
                if op.removal { delta -= 1 }
                if op.kind == 7 { delta += 1 }
            }
            i = op.byObject
        }
        i = replacements[Self.bucket(object)]
        while i != 0 {
            let op = records[i]
            if op.replaced == object { delta -= 1 }
            i = op.byReplacement
        }
        if delta > 0 { return base + min(.max - base, UInt64(delta)) }
        return base - min(base, UInt64(-delta))
    }

    func directoryCounts(_ object: UInt64, size: UInt64, links: UInt64) -> (UInt64, UInt64) {
        var entries = 0, directories = 0
        var i = parents[Self.bucket(object)]
        while i != 0 {
            let op = records[i]
            i = op.byParent
            if op.parent != object { continue }
            switch op.kind {
            case 1, 4, 7: entries += 1
            case 2: entries += 1; directories += 1
            case 5: entries -= 1
            case 6: entries -= 1; directories -= 1
            case 8:
                if op.replaced == 0 {
                    entries += 1
                    if op.directory { directories += 1 }
                }
            default: break
            }
        }
        i = departures[Self.bucket(object)]
        while i != 0 {
            let op = records[i]
            i = op.byDeparture
            if op.offset != object { continue }
            entries -= 1
            if op.directory { directories -= 1 }
        }
        func applying(_ delta: Int, to n: UInt64) -> UInt64 {
            if delta > 0 { return n + min(.max - n, UInt64(delta)) }
            return n - min(max(n, 2) - 2, UInt64(-delta))
        }
        return (applying(entries, to: size), applying(directories, to: links))
    }

    // Only a filter. Every candidate is checked against the full name
    // in its verified record before using the object or tombstone.
    private static func key(_ name: Span<UInt8>) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for i in 0..<name.count { hash = (hash ^ UInt64(name[i])) &* 1099511628211 }
        return hash & 0xffff_ffff
    }

    private static func attrs(_ block: Span<UInt8>) -> Creation {
        Creation(mode: block.zfs64(232), uid: block.zfs64(240), gid: block.zfs64(248), time: block.zfs64(264))
    }

    private func original(_ object: UInt64, read: ZFSRead) -> Entry? {
        let link = creation(object)
        if link == 0 { return .added(object, nil) }
        var block = ZILBlock(repeating: 0)
        let index = Int(link) - 1
        guard load(index, into: &block, read: read), valid(index, block: &block) else { return nil }
        return .added(object, Self.attrs(block.span))
    }

    func find(_ parent: UInt64, name: Span<UInt8>, after: UInt32 = 0, read: ZFSRead) -> Entry? {
        if parents[Self.bucket(parent)] == 0 && departures[Self.bucket(parent)] == 0 { return .base }
        let hash = Self.key(name)
        let key = Self.bucket(hash ^ parent)
        var a = sources[key], b = targets[key]
        var block = ZILBlock(repeating: 0)
        while a > after || b > after {
            let link = max(a, b)
            let op = records[link]
            if link == a { a = op.bySource }
            if link == b { b = op.byTarget }
            let source = op.offset == parent && op.length == name.count && op.nameHash == hash
            let target = op.kind == 8 && op.destination == parent &&
                         op.targetLength == name.count && op.targetHash == hash
            if !source && !target { continue }
            let index = Int(link) - 1
            guard load(index, into: &block, read: read), valid(index, block: &block) else { return nil }
            if source && name.zfsEquals(block.span.extracting(op.nameStart..<(op.nameStart + name.count))) {
                if op.kind == 7 { return original(op.object, read: read) }
                return op.creation ? .added(op.object, Self.attrs(block.span)) : .missing
            }
            if target && name.zfsEquals(block.span.extracting(op.targetStart..<(op.targetStart + name.count))) {
                return original(op.object, read: read)
            }
        }
        return .base
    }

    func visit(_ parent: UInt64, read: ZFSRead, _ body: (Span<UInt8>, UInt64, Creation?) -> Bool) -> Bool {
        var block = ZILBlock(repeating: 0)
        var i = parents[Self.bucket(parent)]
        while i != 0 {
            let link = i
            let op = records[link]
            i = op.byParent
            if op.parent != parent || (!op.creation && op.kind != 7 && op.kind != 8) { continue }
            let index = Int(link) - 1
            guard load(index, into: &block, read: read), valid(index, block: &block) else { return false }
            let start = op.kind == 8 ? op.targetStart : op.nameStart
            let length = op.kind == 8 ? op.targetLength : Int(op.length)
            let name = block.span.extracting(start..<(start + length))
            guard let newer = find(parent, name: name, after: link, read: read) else { return false }
            guard case .base = newer else { continue }
            if op.creation {
                if !body(name, op.object, Self.attrs(block.span)) { break }
            } else {
                guard case let .added(_, attrs) = original(op.object, read: read) else { return false }
                if !body(name, op.object, attrs) { break }
            }
        }
        return true
    }
}
#endif
