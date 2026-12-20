#if NATIVE_DISK && !XFCE && !STORAGE
// A deliberately small FAT32 writer for removable media. Accept a flat
// directory of regular files with contiguous allocation and 8.3 names.
// Validate the whole namespace before exposing any writable files.
struct USBFAT {
    typealias Block = InlineArray<512, UInt8>
    struct Entry {
        let offset: Int
        var first: Int
        var size: Int
        let protected: Bool
    }

    let disk: USBMedia
    private let reserved, stride, info, data, root: Int
    private let partialFAT: Bool
    let unit, clusters: Int
    private(set) var free: Int
    private(set) var failed = false

    private static func get(_ b: borrowing Block, _ offset: Int, _ count: Int = 4) -> Int {
        var v = 0
        for i in 0..<count { v |= Int(b[offset + i]) << (i * 8) }
        return v
    }

    private static func put(_ b: inout Block, _ offset: Int, _ v: Int, _ count: Int = 4) {
        for i in 0..<count { b[offset + i] = UInt8(truncatingIfNeeded: v >> (i * 8)) }
    }

    private func sector(_ c: Int) -> Int { data + (c - 2) * unit }
    private func valid(_ c: Int) -> Bool { c >= 2 && c < clusters + 2 }
    private func blocks(_ n: Int) -> Int { (n + unit * 512 - 1) / (unit * 512) }

    private func read(_ i: Int, _ b: inout Block) -> Bool {
        var bytes = b.mutableSpan
        return USBHost.read(disk, sector: i, into: &bytes)
    }

    private func write(_ i: Int, _ b: borrowing Block) -> Bool {
        USBHost.write(disk, sector: i, bytes: b.span)
    }

    private func mirror(_ i: Int, _ b: inout Block) -> Bool {
        var other = Block(repeating: 0)
        guard i >= 0, i < stride, read(reserved + i, &b),
              read(reserved + stride + i, &other) else { return false }
        for j in 0..<512 where b[j] != other[j] { return false }
        return true
    }

    init?(_ medium: USBMedia) {
        var b = Block(repeating: 0)
        var bytes = b.mutableSpan
        guard USBHost.read(medium, sector: 0, into: &bytes),
              Self.get(b, 510, 2) == 0xaa55, Self.get(b, 11, 2) == 512,
              b[16] == 2, Self.get(b, 17) == 0, Self.get(b, 22, 2) == 0,
              Self.get(b, 40) == 0 else { return nil }
        disk = medium
        unit = Int(b[13])
        reserved = Self.get(b, 14, 2)
        stride = Self.get(b, 36)
        root = Self.get(b, 44)
        info = Self.get(b, 48, 2)
        data = reserved + 2 * stride
        let total = Self.get(b, 32)
        guard unit.nonzeroBitCount == 1, unit <= 128, info > 0, info < reserved,
              info != Self.get(b, 50, 2), total > data, total <= disk.sectors else { return nil }
        // newfs_msdos may leave data sectors after the last addressable
        // FAT entry. Entries 0 and 1 are reserved on both mirrors.
        clusters = min((total - data) / unit, stride * 128 - 2)
        partialFAT = clusters < (total - data) / unit
        free = 0
        guard clusters >= 65525, clusters + 2 <= 0x0fff_fff0, (total - data) / unit <= stride * 128,
              valid(root), read(info, &b), Self.get(b, 0) == 0x41615252,
              Self.get(b, 484) == 0x61417272, Self.get(b, 508) == 0xaa550000,
              mirror(0, &b), Self.get(b, 0) & 0x0fff_ff00 == 0x0fff_ff00,
              Self.get(b, 4) & 0x0fff_ffff == 0x0fff_ffff,
              mirror(root / 128, &b), Self.get(b, (root % 128) * 4) & 0x0fff_ffff >= 0x0fff_fff8
        else { return nil }
    }

    static func upper(_ c: UInt8) -> UInt8 { (97...122).contains(c) ? c - 32 : c }

    private static func encode(_ name: Span<UInt8>, into b: inout Block, at p: Int) -> Bool {
        guard name.count > 0 && name.count <= 12 else { return false }
        for j in 0..<11 { b[p + j] = 32 }
        var j = 0, suffix = false
        for i in 0..<name.count {
            let c = upper(name[i])
            if c == 46 {
                guard !suffix, j > 0, i + 1 < name.count else { return false }
                suffix = true
                j = 8
            } else {
                guard j < (suffix ? 11 : 8),
                      (65...90).contains(c) || (48...57).contains(c) || c == 45 || c == 95
                else { return false }
                b[p + j] = c
                j += 1
            }
        }
        return true
    }

    // Only admit a Windows long-name record if it spells the short name
    // with different casing. Never reuse a slot belonging to a live LFN.
    mutating func load(_ body: (Entry, Span<UInt8>) -> Bool) -> Bool {
        var b = Block(repeating: 0), long = Block(repeating: 0), fat = Block(repeating: 0)
        var expectShort = false, end = false, allocated = 1
        var page = -1
        for i in 0..<unit {
            guard read(sector(root) + i, &b) else { return false }
            for j in 0..<16 {
                let p = j * 32
                if b[p] == 0 { end = true }
                if end || b[p] == 229 {
                    guard !expectShort else { return false }
                    continue
                }
                let attr = b[p + 11]
                if attr == 15 {
                    guard !expectShort, b[p] == 65 else { return false }
                    for k in 0..<32 { long[k] = b[p + k] }
                    expectShort = true
                    continue
                }
                if attr & 8 != 0 {
                    guard !expectShort, attr & 16 == 0 else { return false }
                    continue
                }
                guard attr & 0xd0 == 0 else { return false }
                var name = InlineArray<12, UInt8>(repeating: 0)
                var n = 0
                for k in 0..<11 where b[p + k] != 32 {
                    if k == 8 { name[n] = 46; n += 1 }
                    let c = b[p + k]
                    name[n] = (65...90).contains(c) ? c + 32 : c
                    n += 1
                }
                var check = Block(repeating: 0)
                let leaf = name.span.extracting(0..<n)
                guard Self.encode(leaf, into: &check, at: 0) else { return false }
                for k in 0..<11 where check[k] != b[p + k] { return false }
                if expectShort {
                    var sum: UInt8 = 0
                    for k in 0..<11 { sum = ((sum >> 1) | (sum << 7)) &+ b[p + k] }
                    guard long[13] == sum, long[12] == 0, Self.get(long, 26, 2) == 0 else { return false }
                    for k in 0...n {
                        let at = k < 5 ? 1 + 2 * k : k < 11 ? 14 + 2 * (k - 5) : 28 + 2 * (k - 11)
                        guard long[at + 1] == 0,
                              Self.upper(long[at]) == (k < n ? Self.upper(name[k]) : 0) else { return false }
                    }
                    expectShort = false
                }
                let first = Self.get(b, p + 26, 2) | Self.get(b, p + 20, 2) << 16
                let size = Self.get(b, p + 28)
                let count = blocks(size)
                guard size <= 65536, count == 0 ? first == 0 : valid(first) && valid(first + count - 1)
                else { return false }
                for c in first..<(first + count) {
                    if page != c / 128 {
                        page = c / 128
                        guard mirror(page, &fat) else { return false }
                    }
                    let next = Self.get(fat, c % 128 * 4) & 0x0fff_ffff
                    guard c != root, c + 1 == first + count ? next >= 0x0fff_fff8 : next == c + 1
                    else { return false }
                }
                allocated += count
                guard body(Entry(offset: i * 512 + p, first: first, size: size,
                                 protected: attr & 1 != 0), leaf) else { return false }
            }
            if end { break }
        }
        guard !expectShort, allocated <= clusters else { return false }
        // Do not trust a stale FSInfo free count. Check both copies and
        // reject lost chains before allocating from this volume.
        var unused = 0
        for i in 0...((clusters + 1) / 128) {
            guard mirror(i, &fat) else { return false }
            for j in 0..<128 where valid(i * 128 + j) && Self.get(fat, 4 * j) & 0x0fff_ffff == 0 {
                unused += 1
            }
        }
        guard unused == clusters - allocated else { return false }
        free = unused
        return true
    }

    func overlaps(_ a: Entry, _ b: Entry) -> Bool {
        a.first < b.first + blocks(b.size) && b.first < a.first + blocks(a.size)
    }

    func contents(_ entry: Entry, _ copy: (Int, Span<UInt8>) -> Void) -> Bool {
        var b = Block(repeating: 0)
        for i in 0..<((entry.size + 511) / 512) {
            guard read(sector(entry.first) + i, &b) else { return false }
            copy(i * 512, b.span.extracting(0..<min(512, entry.size - i * 512)))
        }
        return true
    }

    private func change(_ first: Int, count: Int, allocate: Bool) -> Bool {
        var b = Block(repeating: 0), c = first
        while c < first + count {
            let i = c / 128
            guard mirror(i, &b) else { return false }
            while c < first + count && c / 128 == i {
                let p = c % 128 * 4, old = Self.get(b, p)
                let next = c + 1 == first + count ? 0x0fff_ffff : c + 1
                guard (old & 0x0fff_ffff == 0) == allocate else { return false }
                Self.put(&b, p, (old & 0xf000_0000) | (allocate ? next : 0))
                c += 1
            }
            guard write(reserved + i, b), write(reserved + stride + i, b) else { return false }
        }
        return true
    }

    private func clean(_ value: Bool) -> Bool {
        var b = Block(repeating: 0)
        guard mirror(0, &b) else { return false }
        b[7] = value ? b[7] | 8 : b[7] & ~8
        return write(reserved, b) && write(reserved + stride, b) && USBHost.sync(disk)
    }

    mutating func create(_ name: Span<UInt8>) -> Entry? {
        var b = Block(repeating: 0)
        guard !failed else { return nil }
        for i in 0..<unit {
            let pos = sector(root) + i
            guard read(pos, &b) else { return nil }
            for j in 0..<16 where b[j * 32] == 0 {
                let p = j * 32
                // Retain the end marker. Do not expose stale slots beyond it.
                guard p < 480 else { return nil }
                for k in p..<(p + 33) { b[k] = 0 }
                guard Self.encode(name, into: &b, at: p) else { return nil }
                b[p + 11] = 32
                b[p + 16] = 33; b[p + 18] = 33; b[p + 24] = 33
                guard write(pos, b), USBHost.sync(disk) else { failed = true; return nil }
                return Entry(offset: i * 512 + p, first: 0, size: 0, protected: false)
            }
        }
        return nil
    }

    // Build a new chain in free space, flush it before switching the
    // directory pointer and free the old chain only after that is durable.
    mutating func replace(_ entry: inout Entry, bytes: Span<UInt8>) -> Bool {
        guard !failed, !entry.protected, bytes.count <= 65536 else { return false }
        let count = blocks(bytes.count)
        guard count <= free else { return false }
        var b = Block(repeating: 0)
        var first = 0, run = 0
        if count > 0 {
            for c in 2..<(clusters + 2) {
                if c == 2 || c % 128 == 0 {
                    guard mirror(c / 128, &b) else { return false }
                }
                run = Self.get(b, c % 128 * 4) & 0x0fff_ffff == 0 ? run + 1 : 0
                if run == count { first = c + 1 - count; break }
            }
            guard first != 0 else { return false }
        }
        failed = true
        for i in 0..<(count * unit) {
            for j in 0..<512 {
                let index = i * 512 + j
                b[j] = index < bytes.count ? bytes[index] : 0
            }
            guard write(sector(first) + i, b) else { return false }
        }
        let pos = sector(root) + entry.offset / 512, p = entry.offset % 512
        guard clean(false), change(first, count: count, allocate: true), USBHost.sync(disk),
              read(pos, &b) else { return false }
        Self.put(&b, p + 20, first >> 16, 2)
        Self.put(&b, p + 26, first, 2)
        Self.put(&b, p + 28, bytes.count)
        let old = blocks(entry.size)
        guard write(pos, b), USBHost.sync(disk), change(entry.first, count: old, allocate: false),
              read(info, &b) else { return false }
        free += old - count
        // fsck_msdosfs counts trailing clusters which the kernel cannot
        // allocate on a short FAT. In that case invalidate the optional
        // on-disk hint. statfs always reports the actual usable count.
        Self.put(&b, 488, partialFAT ? 0xffff_ffff : free)
        Self.put(&b, 492, 0xffff_ffff)
        guard write(info, b), USBHost.sync(disk), clean(true) else { return false }
        entry.first = first
        entry.size = bytes.count
        failed = false
        return true
    }
}
#endif
