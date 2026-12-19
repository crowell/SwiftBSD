#if STORAGE
// Two complete snapshots occupy disjoint halves of a data volume.
// Sector zero is immutable. Device and RAM addresses derive only from
// the selected format, slot number and a checked byte count.
struct DataVolume {
    #if PACKAGES && XFCE
    #if hasFeature(Embedded)
    typealias Files = PackageInodes
    typealias FileView = PackageInodes.View
    #else
    typealias Files = [TemporaryFile]
    typealias FileView = Span<TemporaryFile>
    #endif
    typealias Payload = PackagePayload
    static let slotBytes = 65536
    static let temporaryBytes = 131072
    // Only the original 128 tmpfs slots have dedicated bytes. Additional
    // inodes live in the metadata window and borrow cache blocks on demand.
    // Neither the disk record range nor the cache's byte offsets change.
    static let temporaryCount = 1536
    static var fileCount: Int { records + temporaryCount }
    static var inlineEnd: Int { records + extentBase / temporaryBytes }
    static var extents: Range<Int> { fileCount..<(fileCount + cacheBlocks) }
    static var cacheBlocks: Int {
        #if hasFeature(Embedded)
        expanded ? 10240 : 11776
        #else
        // Exercise real eviction and refill in small host fixtures.
        expanded ? 32 : 11776
        #endif
    }
    static let extentBytes = slotBytes
    static let extentBase = 16 << 20
    static var capacity: Int { cacheBlocks * slotBytes }
    static var maxFileSize: Int {
        #if NATIVE_DISK
        if NativeDesktop.active { return NativeFiles.maximumFileSize }
        #endif
        return blockCount * slotBytes
    }
    // Avoid displacing libraries and databases for large sequential I/O.
    static var streamThreshold: Int { min(128 << 20, capacity) }
    static let sectors: UInt64 = 3145728 // legacy
    static func supported(_ size: UInt64) -> Bool {
        size == sectors || ((4...64).contains(size >> 21) && size % (1 << 21) == 0)
    }
    #if hasFeature(Embedded)
    // Freeze the geometry on first use. A device error may clear the live
    // capacity, but cannot move volatile inodes or change their backing.
    private static let mediaSectors: UInt64 = {
        #if NATIVE_DISK
        if let layout = VirtioBlock.attachRoot(), layout.packageSectors == 0 { return layout.sectors }
        #endif
        return VirtioBlock.start() ? VirtioBlock.sectors : 0
    }()
    #else
    private static var mediaSectors: UInt64 { VirtioBlock.sectors }
    #endif
    static var expanded: Bool { mediaSectors > sectors }
    static var records: Int {
        #if NATIVE_DISK
        // Budget one addressable native entry per managed frame. Slots
        // are charged only when touched. Keep snapshot geometry fixed.
        if NativeDesktop.active && expanded { return FrameAllocator.capacity - firstSlot }
        #endif
        return expanded ? 131040 : 8192
    }
    static var blockCount: Int {
        #if NATIVE_DISK
        if NativeDesktop.active { return Int(mediaSectors / 128) }
        #endif
        return expanded ? Int((mediaSectors / 2 - UInt64(records + 2)) / 128) : extents.count
    }
    private static let diskMagic = "SBSDBNK7"
    private var store = PackageStore()
    private typealias Directory = InlineArray<65536, UInt8>
    static let firstSlot = 32
    static var slots: Range<Int> { firstSlot..<(firstSlot + records) }
    private static let identity = "SwiftBSD Data v3"
    private static let magic = "SBSDBNK6"
    private static let pooledMagic = "SBSDBNK5"
    private static let smallMagic = "SBSDBNK4"
    private static let legacyMagic = "SBSDBNK3"
    private static let legacyCount = 320
    private var end = 32
    var active: Range<Int> { Self.slots.lowerBound..<end }
    var pool = PackagePool()
    private static let links = true
    #elseif PACKAGES
    static let temporaryBytes = 65536
    static let fileCount = 160
    typealias Files = InlineArray<160, TemporaryFile>
    typealias Payload = PackagePayload
    static let slotBytes = 1 << 20
    static let sectors: UInt64 = 655360
    private typealias Directory = InlineArray<65536, UInt8>
    static let slots = 32..<160
    private static let identity = "SwiftBSD Data v2"
    private static let magic = "SBSDBNK2"
    private static let links = true
    #else
    static let slotBytes = 65536
    static let sectors: UInt64 = 32768
    private typealias Directory = InlineArray<49152, UInt8>
    static let slots = 32..<128
    private static let identity = "SwiftBSD Data v1"
    private static let magic = "SBSDBNK1"
    private static let links = false
    // Keep v1 slot numbers, parent IDs and byte offsets fixed. With Xfce,
    // slots 0...31 and 128...223 are volatile and their 128 KiB payloads
    // follow the original 8 MiB region in memory.
    #if XFCE
    typealias Files = InlineArray<224, TemporaryFile>
    typealias Payload = InlineArray<25165824, UInt8>
    #else
    typealias Files = InlineArray<128, TemporaryFile>
    typealias Payload = InlineArray<8388608, UInt8>
    #endif
    #endif
    private static var secondBank: UInt64 { VirtioBlock.sectors / 2 + 1 }
    private typealias Sector = InlineArray<512, UInt8>
    private typealias Block = InlineArray<65536, UInt8>
    private var bank: UInt64 = 0
    private var generation: UInt64 = 0
    var mounted: Bool { generation != 0 }
    #if PACKAGES
    var quotas = InlineArray<2, DataQuota?>(repeating: nil)
    var accounting: Bool { quotas[0] != nil || quotas[1] != nil }
    func quotaFile(_ i: Int) -> Bool { quotas[0]?.index == i || quotas[1]?.index == i }
    private(set) var dirty = false
    #if XFCE
    // Each v7 directory chunk covers 128 records. A bank bit means that
    // bank has received these exact records and length at a completed
    // barrier. Checksums summarize bytes only, never substitute for a
    // change notification. After mount both copies start untrusted.
    private struct DirectoryPart {
        var banks: UInt8 = 0
        var length = 0
        var checksum: UInt32 = 0
    }
    private var parts = InlineArray<1024, DirectoryPart>(repeating: DirectoryPart())

    private mutating func invalidateDirectory(_ index: Int) {
        #if NATIVE_DISK
        if NativeDesktop.active { return }
        #endif
        parts[(index - Self.slots.lowerBound) / 128].banks = 0
    }

    // Package queries can ask for fstatfs thousands of times while
    // traversing an unchanged volume. Count inodes and blocks together.
    // Open or mapped unlinked files can lose their last reference without
    // changing the directory, so do not cache while any remain charged.
    private var totals: (files: Int, blocks: Int)?

    mutating func usage(_ files: FileView) -> (files: Int, blocks: Int) {
        if let totals { return totals }
        var count = 0, blocks = 0
        var stable = true
        for i in active {
            let entry = files[i]
            if entry.reusable(i) { continue }
            if entry.links == 0 { stable = false }
            count += 1
            let length = PackagePool.count(entry.size)
            blocks = min(blocks, Int.max - length) + length
        }
        if stable { totals = (count, blocks) }
        return (count, blocks)
    }

    mutating func changed(_ index: Int) {
        precondition(Self.slots.contains(index))
        totals = nil
        #if NATIVE_DISK
        if NativeDesktop.active { NativeDesktop.changed(index) }
        #endif
        if Self.expanded { invalidateDirectory(index) }
        end = max(end, index + 1)
        dirty = true
    }

    mutating func collectMappings() {
        for i in 0..<pool.blocks.count where UserSpace.needsFileSync(Self.fileCount + i) {
            guard let owner = pool.blocks[i].owner, Self.slots.contains(owner) else { continue }
            pool.blocks[i].banks = 0
            pool.blocks[i].dirtyPages = .max
            #if NATIVE_DISK
            if NativeDesktop.active { NativeDesktop.changed(owner) }
            #endif
            if Self.expanded { invalidateDirectory(owner) }
            dirty = true
        }
    }
    #else
    // Which banks have received this slot since its last modification?
    // The cache starts empty even on a successful mount. Only the sector
    // payload is reusable. Every commit still publishes a full directory.
    private struct Copy {
        var banks: UInt8 = 0
        var size = 0
        var checksum: UInt64 = 0
    }
    private var copies = InlineArray<128, Copy>(repeating: Copy())

    mutating func changed(_ index: Int) {
        precondition(Self.slots.contains(index))
        copies[index - Self.slots.lowerBound].banks = 0
        dirty = true
    }
    #endif
    #else
    var dirty = false
    #endif

    static func offset(_ index: Int) -> Int {
        #if PACKAGES && XFCE
        precondition(extents.contains(index))
        return extentBase + (index - extents.lowerBound) * slotBytes
        #else
        precondition(slots.contains(index))
        return (2 << 20) + (index - slots.lowerBound) * slotBytes
        #endif
    }

    private static func sector(_ bank: UInt64, _ index: Int) -> UInt64 {
        #if PACKAGES && XFCE
        return bank + UInt64(1 + records) + UInt64((offset(index) - extentBase) / 512)
        #else
        return bank + UInt64(1 + slots.count) + UInt64(index - slots.lowerBound) * UInt64(slotBytes / 512)
        #endif
    }

    private static func contents<T>(_ bytes: borrowing Payload, _ index: Int, _ size: Int,
                                    _ body: (Span<UInt8>) -> T) -> T {
        let start = offset(index)
        #if PACKAGES
        return bytes.withBytes(start..<(start + size), body)
        #else
        return body(bytes.span.extracting(start..<(start + size)))
        #endif
    }

    private static func valid(kind: UInt8, mode: UInt64, size: UInt64, backing: Int) -> Bool {
        #if PACKAGES && XFCE
        guard extents.contains(backing), size <= maxFileSize,
              expanded || size <= (extents.upperBound - backing) * slotBytes else { return false }
        #else
        guard slots.contains(backing), size <= slotBytes else { return false }
        #endif
        return switch kind {
        case 0: mode <= 0o777
        case 1: mode <= 0o1777 && size == 0
        case 2: links && mode <= 0o777 && (1...1023).contains(size)
        #if PACKAGES && XFCE
        case 3: mode == 0 && size == 0
        #endif
        default: false
        }
    }

    private static func validLink(_ target: Span<UInt8>) -> Bool {
        for i in 0..<target.count where target[i] == 0 { return false }
        return true
    }

    private static let table: InlineArray<256, UInt32> = {
        var table = InlineArray<256, UInt32>(repeating: 0)
        for i in 0..<256 {
            var n = UInt32(i)
            for _ in 0..<8 { n = (n >> 1) ^ (n & 1 == 1 ? 0xedb88320 : 0) }
            table[i] = n
        }
        return table
    }()

    #if PACKAGES && XFCE
    // Slicing-by-eight for the IEEE CRC32 used by every v7 payload.
    // Each table applies one further zero byte to the previous remainder.
    private static let slices: InlineArray<1792, UInt32> = {
        var result = InlineArray<1792, UInt32>(repeating: 0)
        for i in 0..<1792 {
            let r = i < 256 ? table[i] : result[i - 256]
            result[i] = (r >> 8) ^ table[Int(r & 255)]
        }
        return result
    }()
    #endif

    #if PACKAGES && XFCE && arch(arm64) && hasFeature(Embedded)
    private static let hardwareCRC = arm64_has_crc32() != 0
    #endif

    static func crc(_ data: Span<UInt8>, after checksum: UInt64 = 0) -> UInt64 {
        var n = ~UInt32(checksum)
        var offset = 0
        #if PACKAGES && XFCE
        #if arch(arm64) && hasFeature(Embedded)
        if hardwareCRC {
            // ARM CRC32X uses the same reflected IEEE polynomial. Keep
            // the running accumulator uncomplemented between chunks.
            let bytes = data.bytes
            let bulk = data.count & ~31
            while offset < bulk {
                n = arm64_crc32_words(n,
                    bytes.load(fromByteOffset: offset, as: UInt64.self),
                    bytes.load(fromByteOffset: offset + 8, as: UInt64.self),
                    bytes.load(fromByteOffset: offset + 16, as: UInt64.self),
                    bytes.load(fromByteOffset: offset + 24, as: UInt64.self))
                offset += 32
            }
        }
        #endif
        let end = data.count & ~7
        while offset < end {
            let word = UInt64(n) ^ UInt64(littleEndian: data.bytes.load(fromByteOffset: offset, as: UInt64.self))
            let a = slices[1536 + Int(word & 255)] ^ slices[1280 + Int((word >> 8) & 255)]
            let b = slices[1024 + Int((word >> 16) & 255)] ^ slices[768 + Int((word >> 24) & 255)]
            let c = slices[512 + Int((word >> 32) & 255)] ^ slices[256 + Int((word >> 40) & 255)]
            let d = slices[Int((word >> 48) & 255)] ^ table[Int(word >> 56)]
            n = a ^ b ^ c ^ d
            offset += 8
        }
        #endif
        for i in offset..<data.count { n = (n >> 8) ^ table[Int((n ^ UInt32(data[i])) & 255)] }
        return UInt64(~n)
    }

    private static func header(_ start: UInt64) -> (generation: UInt64, checksum: UInt64, records: Int) {
        var header = Sector(repeating: 0)
        var buffer = header.mutableSpan
        guard VirtioBlock.read(start, into: &buffer),
              crc(header.span.extracting(0..<24)) == header.span.littleWord(at: 24)
        else { return (0, 0, 0) }
        let tag = header.span.extracting(0..<8)
        let checksum = header.span.littleWord(at: 16)
        #if PACKAGES && XFCE
        // Legacy banks have a bare CRC32. New ones authenticate the
        // occupied directory prefix length in the high half as well.
        let count = checksum >> 32
        let records: Int
        if expanded {
            guard tag.equals(diskMagic), count > 0, count <= slots.count else { return (0, 0, 0) }
            records = slots.count
        } else if tag.equals(legacyMagic) && count == 0 { records = legacyCount }
        else {
            if tag.equals(smallMagic) { records = 2048 }
            else if tag.equals(magic) { records = 8192 }
            else if tag.equals(pooledMagic) { records = 8192 }
            else { return (0, 0, 0) }
            guard count > 0 && count <= records else { return (0, 0, 0) }
        }
        #else
        guard tag.equals(magic) else { return (0, 0, 0) }
        let records = slots.count
        #endif
        return (header.span.littleWord(at: 8), checksum, records)
    }

    // The block driver also checks this before exposing a GPT partition.
    // Geometry must not query mediaSectors while the driver is starting.
    static func validIdentity(_ bytes: Span<UInt8>, sectors size: UInt64) -> Bool {
        guard bytes.count == 512, bytes.littleWord(at: 16) == size else { return false }
        let tag = bytes.extracting(0..<16)
        #if PACKAGES && XFCE
        if size > sectors {
            guard tag.equals("SwiftBSD Data v7") else { return false }
        } else if !tag.equals(identity) { return false }
        #else
        guard tag.equals(identity) else { return false }
        #endif
        for i in 24..<512 where bytes[i] != 0 { return false }
        return true
    }

    mutating func mount(_ files: inout Files, _ bytes: inout Payload) -> Bool {
        var identity = Sector(repeating: 0)
        var buffer = identity.mutableSpan
        #if NATIVE_DISK && PACKAGES && XFCE
        if NativeDesktop.active {
            guard !mounted, Self.expanded, NativeFiles.writable,
                  let loaded = NativeDesktop.mount(&files) else { return false }
            end = loaded
            generation = 1
            return true
        }
        #endif
        guard !mounted, VirtioBlock.start() else { return false }
        #if PACKAGES && XFCE
        guard Self.supported(VirtioBlock.sectors) else { return false }
        #else
        guard VirtioBlock.sectors == Self.sectors else { return false }
        #endif
        guard VirtioBlock.read(0, into: &buffer),
              Self.validIdentity(identity.span, sectors: VirtioBlock.sectors) else { return false }
        let first = Self.header(1)
        let second = Self.header(Self.secondBank)
        for attempt in 0..<2 {
            let newerFirst = first.generation >= second.generation
            let left = (attempt == 0) == newerFirst
            let candidate = left ? first : second
            let start: UInt64 = left ? 1 : Self.secondBank
            for i in Self.slots { files[i] = TemporaryFile() }
            var incompatible = false
            if candidate.generation > 0,
               load(start, candidate.checksum, candidate.records, &files, &bytes, &incompatible) {
                #if PACKAGES && XFCE
                for i in Self.slots where files[i].name.count != 0 {
                    end = i + 1
                    if files[i].extent >= 0 { pool.claim(i, files[i].run) }
                }
                #endif
                #if PACKAGES && XFCE
                totals = nil
                #endif
                bank = start
                generation = candidate.generation
                return true
            }
            // A valid newer snapshot may be incompatible with this base.
            // Never mount the older one and overwrite the newer data on sync.
            if incompatible { break }
            #if PACKAGES && XFCE
            // A bad checksum can reject a bank after its block locations
            // were decoded. The fallback may have a shorter directory.
            if Self.expanded && candidate.generation > 0 {
                for i in Self.slots { store.saved[i] = PackageStore.Place() }
            }
            #endif
        }
        for i in Self.slots { files[i] = TemporaryFile() }
        return false
    }

    #if PACKAGES && XFCE
    // CRC32(A || B) = shift(CRC32(A), count(B)) XOR CRC32(B).
    // A full directory chunk is 2^16 bytes. Square the one-byte
    // zero-input transformation 16 times, once for the entire boot.
    private typealias CRCShift = InlineArray<32, UInt32>
    private static func apply(_ transform: borrowing CRCShift, _ input: UInt32) -> UInt32 {
        var value: UInt32 = 0
        for i in 0..<32 where input & (1 << i) != 0 { value ^= transform[i] }
        return value
    }

    private static let shiftChunk: CRCShift = {
        var shift = CRCShift(repeating: 0)
        for i in 0..<32 {
            let n: UInt32 = 1 << i
            shift[i] = (n >> 8) ^ table[Int(n & 255)]
        }
        for _ in 0..<16 {
            let prior = shift
            for i in 0..<32 { shift[i] = apply(prior, prior[i]) }
        }
        return shift
    }()

    private mutating func writeDirectory(_ data: Span<UInt8>, to bank: UInt64, at offset: Int,
                                         after crc: UInt64) -> UInt64? {
        let sector = bank + 1 + UInt64(offset / 512)
        let index = offset / 65536
        let bit: UInt8 = bank == 1 ? 1 : 2
        if !Self.expanded || parts[index].banks & bit == 0 {
            guard VirtioBlock.write(sector, from: data) else { return nil }
            if !Self.expanded { return Self.crc(data, after: crc) }
            parts[index].checksum = UInt32(Self.crc(data))
        }
        var prefix = UInt32(crc)
        if data.count == 65536 {
            prefix = Self.apply(Self.shiftChunk, prefix)
        } else {
            // Only the final chunk can have a short length.
            for _ in 0..<data.count { prefix = (prefix >> 8) ^ Self.table[Int(prefix & 255)] }
        }
        return UInt64(prefix ^ parts[index].checksum)
    }

    // Bank 4 stores CRC32 of the sequence of little-endian CRC32s of
    // its 64 KiB blocks. A small write need only hash its own blocks.
    private static func fold(_ previous: UInt32, _ checksum: UInt32) -> UInt32 {
        var n = previous ^ checksum
        for _ in 0..<4 { n = (n >> 8) ^ table[Int(n & 255)] }
        return n
    }
    #endif

    #if PACKAGES
    // Negative parent IDs below the six reserved roots refer to read-only
    // directory entries. Store canonical paths so an image rebuild cannot
    // silently redirect writes.
    static func same(_ a: Span<UInt8>, _ b: Span<UInt8>) -> Bool {
        guard a.count == b.count else { return false }
        var offset = 0
        let end = a.count & ~15
        while offset < end {
            if a.bytes.load(fromByteOffset: offset, as: UInt128.self) !=
                b.bytes.load(fromByteOffset: offset, as: UInt128.self) { return false }
            offset += 16
        }
        for i in offset..<a.count where a[i] != b[i] { return false }
        return true
    }

    #if XFCE
    // Rebuild from validated names on mount. A chain stores only slot
    // numbers, never pointers or user-provided links. Zero terminates it.
    // The complete name and parent on the inode disambiguate collisions.
    struct NameIndex {
        private var heads = InlineArray<8192, UInt32>(repeating: 0)
        private struct Links {
            private var initial = InlineArray<131072, UInt32>(repeating: 0)
            subscript(_ i: Int) -> UInt32 {
                get {
                    #if NATIVE_DISK
                    if i >= initial.count { return NativeDesktop.extraLink(i) }
                    #endif
                    return initial[i]
                }
                set {
                    #if NATIVE_DISK
                    if i >= initial.count { NativeDesktop.setExtraLink(i, newValue); return }
                    #endif
                    initial[i] = newValue
                }
            }
        }
        private var next = Links()

        private static func bucket(_ parent: Int, _ name: Span<UInt8>) -> Int {
            var hash = UInt32(truncatingIfNeeded: parent) &* 16777619
            for i in 0..<name.count { hash = (hash ^ UInt32(name[i])) &* 16777619 }
            return Int((hash ^ (hash >> 16)) & 8191)
        }

        private static func bucket(_ file: borrowing TemporaryFile) -> Int {
            bucket(file.parent, file.name.bytes.span.extracting(0..<file.name.count))
        }

        func lookup(_ parent: Int, _ name: Span<UInt8>, _ files: DataVolume.FileView) -> Int? {
            var i = Int(heads[Self.bucket(parent, name)])
            while i != 0 {
                if files[i].parent == parent, files[i].name.count == name.count,
                   DataVolume.same(files[i].name.bytes.span.extracting(0..<name.count), name) {
                    return i
                }
                i = Int(next[i])
            }
            return nil
        }

        mutating func insert(_ i: Int, _ files: DataVolume.FileView) {
            let key = Self.bucket(files[i])
            next[i] = heads[key]
            heads[key] = UInt32(i)
        }

        mutating func remove(_ i: Int, _ files: DataVolume.FileView) {
            let key = Self.bucket(files[i])
            var slot = Int(heads[key]), previous = 0
            while slot != 0 && slot != i {
                previous = slot
                slot = Int(next[slot])
            }
            precondition(slot == i)
            if previous == 0 { heads[key] = next[i] }
            else { next[previous] = next[i] }
            next[i] = 0
        }
    }

    // pw(8) and pwd_mkdb(8) write regular sibling files and atomically
    // rename them. Only these names, ownership and modes may shadow /etc.
    enum Account {
        case group, master, passwd, pwd, spwd

        init?(_ name: Span<UInt8>, temporary: Bool) {
            if !temporary {
                if name.equals("group") { self = .group }
                else if name.equals("master.passwd") { self = .master }
                else if name.equals("passwd") { self = .passwd }
                else if name.equals("pwd.db") { self = .pwd }
                else if name.equals("spwd.db") { self = .spwd }
                else { return nil }
                return
            }
            if name.equals("pwd.db.tmp") { self = .pwd; return }
            if name.equals("spwd.db.tmp") { self = .spwd; return }
            let start: Int
            if name.count == 12 && name.extracting(0..<6).equals("group.") {
                self = .group
                start = 6
            } else if (name.count == 9 || name.count == 14) && name.extracting(0..<3).equals("pw.") {
                if name.count == 14 {
                    guard name.extracting(9..<14).equals(".orig") else { return nil }
                    self = .passwd
                } else { self = .master }
                start = 3
            } else { return nil }
            for i in start..<(start + 6) {
                switch name[i] {
                case 48...57, 65...90, 97...122: break
                default: return nil
                }
            }
        }

        var mode: UInt64 { self == .master || self == .spwd ? 0o600 : 0o644 }

        func accepts(_ file: FilePermissions) -> Bool {
            file.uid == 0 && file.gid == 0 && file.mode & ~mode == 0
        }
    }

    static func accountParent(_ parent: Int) -> Bool {
        parent <= -7 && BaseImage.path(-7 - parent, { $0.equals("/etc") }) == true
    }

    // Package state must survive a cold boot. The release does not ship
    // /var/lib. Allow its creation and new service directories below
    // /var/db, /var/cache and /var/spool, preserving base files.
    static func stateDirectory(_ parent: Int, child: Span<UInt8>) -> Bool {
        guard parent <= -7, BaseImage.lookup(-7 - parent, child) == nil else { return false }
        return BaseImage.path(-7 - parent) { path in
            (path.equals("/var") && child.equals("lib")) ||
                path.equals("/var/cache") || path.equals("/var/db") || path.equals("/var/spool")
        } == true
    }

    static func localParent(_ index: Int, merging: Bool = false) -> Int? {
        #if NATIVE_DISK
        if NativeFiles.owns(index) { return nil }
        #endif
        let allowed = BaseImage.path(index) { path in
            if merging && (path.equals("/etc") || path.equals("/var") ||
                           path.equals("/var/cache") || path.equals("/var/db") || path.equals("/var/spool")) { return true }
            return path.count >= 10 && path.count <= 128 &&
            path.extracting(0..<10).equals("/usr/local") && (path.count == 10 || path[10] == 47)
        }
        return allowed == true ? -7 - index : nil
    }
    #endif

    // A package hook may append to the guest's list of login shells.
    // Permit precisely this existing regular file, never a directory or
    // symlink. Desktop account updates have their own narrow rules.
    private static func overlayParent(_ parent: Int, child: Span<UInt8>, kind: UInt8) -> Int? {
        if kind == 0, child.equals("shells"), BaseImage.path(parent, { $0.equals("/etc") }) == true,
           let index = BaseImage.lookup(parent, child), BaseImage.stat(index)?.mode == 0o100644 {
            return -7 - parent
        }
        #if XFCE
        if accountParent(-7 - parent) {
            guard kind == 0 else { return nil }
            if let account = Account(child, temporary: false) {
                guard let id = BaseImage.lookup(parent, child),
                      BaseImage.stat(id)?.mode == 0o100000 | account.mode else { return nil }
            } else {
                guard Account(child, temporary: true) != nil, BaseImage.lookup(parent, child) == nil else { return nil }
            }
            return -7 - parent
        }
        if kind == 1 && stateDirectory(-7 - parent, child: child) { return -7 - parent }
        return localParent(parent)
        #else
        return nil
        #endif
    }

    #if XFCE
    // An updated desktop may ship directories that pkg created on an older
    // disk. Fold identical directory nodes into the base after validating
    // the complete snapshot. Keep every payload in its original slot.
    // No block writes occur during mount, even on a failed reconciliation.
    static func coalesceDirectories(_ files: inout Files, _ seen: inout NameIndex,
                                    _ range: Range<Int>) -> Bool {
        var repeatPass = true
        while repeatPass {
            repeatPass = false
            for i in range where files[i].name.count > 0 {
                let item = files[i]
                // Directories have no payload. Their on-disk extents are
                // nonnegative. Negative base IDs are transient redirects.
                if item.isDirectory && item.extent <= -7 { continue }
                let parent = item.parent
                let leaf = item.name.bytes.span.extracting(0..<item.name.count)
                if parent >= firstSlot {
                    guard range.contains(parent), files[parent].isDirectory else { return false }
                    let target = files[parent].extent
                    if target > -7 { continue }
                    guard localParent(-7 - target) == target,
                          seen.lookup(target, leaf, files.span) == nil else { return false }
                    seen.remove(i, files.span)
                    files[i].parent = target
                    seen.insert(i, files.span)
                } else if !item.isDirectory { continue }
                let target = files[i].parent
                guard target <= -7, let base = BaseImage.lookup(-7 - target, leaf) else { continue }
                guard let info = BaseImage.stat(base) else { return false }
                if info.mode & 0o170000 != 0o040000 {
                    if item.isDirectory { return false }
                    continue
                }
                guard item.isDirectory, item.userFlags == 0,
                      info.mode == 0o040000 | item.attributes.mode,
                      info.uid == item.attributes.uid, info.gid == item.attributes.gid,
                      let destination = localParent(base) else { return false }
                // Keep the name indexed until all moves finish, so a
                // duplicate cannot disappear by merging its directory first.
                files[i].extent = destination
                // Slot order need not follow the directory tree. Every
                // extra pass consumes a directory on a bounded base path.
                repeatPass = true
            }
        }
        for i in range where files[i].isDirectory && files[i].extent <= -7 {
            seen.remove(i, files.span)
            files[i] = TemporaryFile()
        }
        return true
    }
    #endif

    private static func restoreParent(_ path: Span<UInt8>, child: Span<UInt8>, kind: UInt8,
                                      merging: inout Bool) -> Int? {
        var parent = BaseImage.root, start = 1
        while start < path.count {
            var end = start
            while end < path.count && path[end] != 47 { end += 1 }
            guard let next = BaseImage.lookup(parent, path.extracting(start..<end)),
                  let info = BaseImage.stat(next), info.mode & 0o170000 == 0o040000 else { return nil }
            parent = next
            start = end + 1
        }
        guard BaseImage.path(parent, { same($0, path) }) == true else { return nil }
        if !path.equals("/etc"), let base = BaseImage.lookup(parent, child) {
            // An existing directory must stay visible. Admit matching
            // pairs provisionally until the full tree and metadata are known.
            guard let info = BaseImage.stat(base) else { return nil }
            if info.mode & 0o170000 == 0o040000 {
                #if XFCE
                guard kind == 1, localParent(base) != nil else { return nil }
                merging = true
                #else
                return nil
                #endif
            } else if kind == 1 { return nil }
        }
        return overlayParent(parent, child: child, kind: kind)
    }
    #endif

    private mutating func load(_ start: UInt64, _ checksum: UInt64, _ records: Int, _ files: inout Files,
                             _ bytes: inout Payload, _ incompatible: inout Bool) -> Bool {
        var directory = Directory(repeating: 0)
        #if PACKAGES && XFCE
        let legacy = checksum >> 32 == 0
        let count = legacy ? Self.legacyCount : Int(checksum >> 32)
        var occupied = PackageStore.Space()
        store.used = 0
        var seen = NameIndex()
        #else
        let count = Self.slots.count
        #endif
        // Stream the directory in bounded chunks. Its size on disk
        // must not determine the kernel stack required by mount or sync.
        var directoryCRC: UInt64 = 0
        #if PACKAGES
        var merging = false, unresolved = false
        #endif
        var block = Block(repeating: 0)
        for i in Self.slots.lowerBound..<(Self.slots.lowerBound + count) {
            let pos = (i - Self.slots.lowerBound) * 512
            let offset = pos % directory.count
            if offset == 0 {
                let n = min(directory.count, count * 512 - pos)
                var part = directory.mutableSpan._consumingExtracting(0..<n)
                guard VirtioBlock.read(start + 1 + UInt64(pos / 512), into: &part) else { return false }
                directoryCRC = Self.crc(part.span, after: directoryCRC)
            }
            let record = directory.span.extracting(offset..<(offset + 512))
            let length = Int(record[0])
            if length == 0 { continue }
            #if PACKAGES && XFCE
            let parent = Int(record[1]) | (Int(record[4]) << 8) | (Self.expanded ? Int(record[5]) << 16 : 0)
            #else
            let parent = Int(record[1])
            #endif
            // Bytes 6 and 7 were zero-filled in earlier snapshots.
            let flags = UInt16(record[6]) | UInt16(record[7]) << 8
            guard UInt64(flags) & ~TemporaryFile.userFlagMask == 0 else { return false }
            let mode = record.littleWord(at: 8)
            let uid = record.littleWord(at: 16)
            let gid = record.littleWord(at: 24)
            let size = record.littleWord(at: 32)
            let name = TemporaryFile.Name(record.extracting(64..<(64 + length)))
            #if PACKAGES && XFCE
            if legacy {
                let extent = Int(record[5])
                if extent == 0 {
                    guard size <= 2 << 20 else { return false }
                    files[i].extent = (i - Self.slots.lowerBound) * 32
                } else {
                    guard extent <= 6, size > 2 << 20 && size <= 16 << 20 else { return false }
                    files[i].extent = 10240 + (extent - 1) * 256
                }
            } else {
                let extent = record.littleWord(at: 48)
                guard record[5] <= (Self.expanded ? 1 : 0), extent < Self.blockCount, size != 0 || extent == 0 else { return false }
                if Self.expanded {
                    guard size <= Self.maxFileSize else { return false }
                    let length = PackagePool.count(Int(size))
                    guard occupied.take(Int(extent), length, Self.blockCount) else { return false }
                    store.used += length
                    store.saved[i] = PackageStore.Place(first: UInt32(extent), count: UInt32(length),
                                                       crc: UInt32(truncatingIfNeeded: record.littleWord(at: 40)))
                    if size > 0 { files[i].extent = -1 }
                } else { files[i].extent = Int(extent) }
            }
            #endif
            let backing = files[i].backing(i)
            guard Self.valid(kind: record[2], mode: mode, size: size, backing: backing),
                  uid < UInt32.max, gid < UInt32.max,
                  length != 1 || name.bytes[0] != 46,
                  length != 2 || name.bytes[0] != 46 || name.bytes[1] != 46 else { return false }
            for n in 0..<length where name.bytes[n] == 0 || name.bytes[n] == 47 { return false }
            let parentIndex: Int
            #if PACKAGES
            let pathLength = Int(record[3])
            if pathLength > 0 {
                guard parent == 0, pathLength <= 128 else { return false }
                let ref = Self.restoreParent(record.extracting(384..<(384 + pathLength)),
                                             child: record.extracting(64..<(64 + length)),
                                             kind: record[2], merging: &merging)
                #if XFCE
                if let ref, Self.accountParent(ref) {
                    let leaf = name.bytes.span.extracting(0..<length)
                    if !leaf.equals("shells") {
                        guard let account = Account(leaf, temporary: false) ?? Account(leaf, temporary: true),
                              account.accepts(FilePermissions(uid: uid, gid: gid, mode: mode)) else { return false }
                    }
                }
                #endif
                if let ref { parentIndex = ref }
                else {
                    // Defer rejection until all CRCs have been checked.
                    // This temporary index is outside the base and unique
                    // per record. It never reaches the mounted namespace.
                    unresolved = true
                    parentIndex = -7 - BaseImage.count - i
                }
            } else {
                guard parent == 0 || Self.slots.contains(parent) else { return false }
                parentIndex = parent == 0 ? -4 : parent
            }
            #else
            guard parent == 0 || Self.slots.contains(parent) else { return false }
            parentIndex = parent == 0 ? -4 : parent
            #endif
            #if PACKAGES && XFCE
            guard seen.lookup(parentIndex, name.bytes.span.extracting(0..<length), files.span) == nil else { return false }
            #else
            for j in Self.slots.lowerBound..<i where files[j].parent == parentIndex && files[j].name.count == length {
                var equal = true
                for k in 0..<length where files[j].name.bytes[k] != name.bytes[k] { equal = false; break }
                if equal { return false }
            }
            #endif
            files[i].name = name
            files[i].parent = parentIndex
            #if PACKAGES && XFCE
            if record[2] == 3 {
                let target = record.littleWord(at: 56)
                guard records >= 8192, target >= Self.slots.lowerBound, target < Self.slots.lowerBound + count else { return false }
                files[i].linked = Int(target)
            }
            seen.insert(i, files.span)
            #endif
            files[i].isDirectory = record[2] == 1
            files[i].isSymlink = record[2] == 2
            files[i].attributes = FilePermissions(uid: uid, gid: gid, mode: mode)
            files[i].userFlags = flags
            files[i].size = Int(size)
            #if PACKAGES
            func stamp(_ at: Int) -> FileTime {
                FileTime(seconds: record.littleWord(at: at), nanos: record.littleWord(at: at + 8))
            }
            for j in 0..<4 where record.littleWord(at: 328 + j * 16) >= 1_000_000_000 { return false }
            files[i].times = FileTimes(access: stamp(320), modified: stamp(336),
                                       changed: stamp(352), birth: stamp(368))
            #endif
            if size > 0 {
                // Never read past the final occupied sector. The rounded
                // DMA tail and bytes from failed banks are outside st_size.
                let base = Self.offset(backing)
                #if PACKAGES && XFCE
                let first = Self.expanded ? Int(store.saved[i].first) : files[i].extent
                if !Self.expanded && !occupied.take(first, files[i].run.count, Self.blockCount) { return false }
                let source = start + UInt64(1 + records + first * (Self.slotBytes / 512))
                var digest = UInt32.max
                #else
                let source = Self.sector(start, backing)
                #endif
                var cursor = 0
                while cursor < Int(size) {
                    let n = min(block.count, Int(size) - cursor)
                    let rounded = (n + 511) & ~511
                    var chunk = block.mutableSpan._consumingExtracting(0..<rounded)
                    guard VirtioBlock.read(source + UInt64(cursor / 512), into: &chunk) else { return false }
                    #if PACKAGES && XFCE
                    let data = block.span.extracting(0..<n)
                    if !Self.expanded { bytes.store(data, at: base + cursor) }
                    if record[2] == 2, !Self.validLink(data) { return false }
                    if !legacy { digest = Self.fold(digest, UInt32(Self.crc(data))) }
                    #else
                    for j in 0..<n { bytes[base + cursor + j] = chunk[j] }
                    #endif
                    cursor += n
                }
                #if PACKAGES && XFCE
                if Self.expanded {
                    guard UInt64(~digest) == record.littleWord(at: 40) else { return false }
                    continue
                }
                #endif
                let checked = Self.contents(bytes, backing, Int(size)) { data in
                    #if PACKAGES && XFCE
                    let sum = legacy ? Self.crc(data) : UInt64(~digest)
                    #else
                    let sum = Self.crc(data)
                    #endif
                    return sum == record.littleWord(at: 40) && (record[2] != 2 || Self.validLink(data))
                }
                guard checked else { return false }
            }
        }
        #if PACKAGES && XFCE
        guard directoryCRC == checksum & 0xffff_ffff else { return false }
        #else
        guard directoryCRC == checksum else { return false }
        #endif
        // Reject orphans and loops before exposing any entry to path lookup.
        for i in Self.slots where files[i].name.count > 0 {
            #if PACKAGES && XFCE
            if let target = files[i].linked {
                guard files[target].name.count > 0 && files[target].linked == nil &&
                      !files[target].isDirectory && !files[target].isSymlink &&
                      !Self.accountParent(files[target].parent) else { return false }
                files[target].aliases += 1
            }
            #endif
            var parent = files[i].parent
            var remaining = Self.slots.count
            while parent != -4 {
                #if PACKAGES
                if parent <= -7 { break } // base overlay, checked separately
                #endif
                guard remaining > 0, Self.slots.contains(parent), files[parent].isDirectory else { return false }
                remaining -= 1
                parent = files[parent].parent
            }
        }
        #if PACKAGES
        incompatible = unresolved
        #if XFCE
        if !unresolved && merging {
            incompatible = !Self.coalesceDirectories(&files, &seen, Self.firstSlot..<(Self.firstSlot + count))
        }
        #endif
        if incompatible { return false }
        #endif
        return true
    }

    #if PACKAGES && XFCE
    private static func location(_ bank: UInt64, _ block: Int) -> UInt64 {
        bank + UInt64(1 + records + block * (slotBytes / 512))
    }

    // Skip an entire group of 128 inodes already current in this bank.
    private func nextRecord(_ cursor: inout Int, _ limit: Int, skipping mask: UInt8) -> Int? {
        while cursor < limit {
            let i = cursor
            let j = (i - Self.slots.lowerBound) / 128
            if parts[j].banks & mask == 0 {
                cursor += 1
                return i
            }
            cursor = Self.slots.lowerBound + (j + 1) * 128
        }
        return nil
    }

    private mutating func updateLayout(_ files: FileView, _ candidates: Range<Int>, _ bit: UInt8) -> Bool {
        guard store.mapped && staged == nil && store.overwritten == 0 else { return false }
        var cursor = candidates.lowerBound
        while let i = nextRecord(&cursor, candidates.upperBound, skipping: bit) {
            let file = files[i]
            if !PackageStore.live(file) { store.forget(i); continue }
            if !store.place(i, PackagePool.count(file.size), Self.blockCount) { return false }
        }
        return true
    }

    // A cold mount has no trusted mirror bits. Read the inactive block
    // before rewriting it and reuse it only after a complete comparison,
    // including the sector padding. Never trust a stale directory or CRC.
    private static func mirror(_ sector: UInt64, to target: UInt64, into source: inout MutableSpan<UInt8>) -> Bool {
        #if hasFeature(Embedded)
        if let result = VirtioBlock.readAndMirror(sector, comparing: target, into: &source) { return result }
        #endif
        var existing = Block(repeating: 0)
        var part = existing.mutableSpan._consumingExtracting(0..<source.count)
        guard VirtioBlock.read(sector, into: &source), VirtioBlock.read(target, into: &part) else { return false }
        return same(part.span, source.span) || VirtioBlock.write(target, from: source.span)
    }

    // Refill the cache or copy an unchanged nonresident file across banks.
    // Always validate the complete payload before publishing the new copy.
    private mutating func transfer(_ i: Int, _ size: Int, caching first: Int,
                                   _ bytes: borrowing Payload, to start: UInt64 = 0) -> Bool {
        let place = store.saved[i]
        if start != 0 && place.mirrored && place.first == place.planned { return true }
        var block = Block(repeating: 0)
        var digest = UInt32.max
        for n in 0..<Int(place.count) {
            let length = min(Self.slotBytes, size - n * Self.slotBytes)
            let rounded = (length + 511) & ~511
            var part = block.mutableSpan._consumingExtracting(0..<rounded)
            let source = Self.location(bank, Int(place.first) + n)
            if start != 0 && place.first == place.planned {
                let target = Self.location(start, Int(place.planned) + n)
                guard Self.mirror(source, to: target, into: &part) else { return false }
            } else if !VirtioBlock.read(source, into: &part) { return false }
            let data = part.span.extracting(0..<length)
            let sum = UInt32(Self.crc(data))
            digest = Self.fold(digest, sum)
            if start == 0 {
                bytes.store(data, at: Self.offset(Self.fileCount + first + n))
                pool.blocks[first + n].length = UInt32(length)
                pool.blocks[first + n].checksum = sum
                pool.blocks[first + n].banks = place.mirrored ? 3 : bank == 1 ? 1 : 2
            } else if place.first != place.planned {
                let target = Self.location(start, Int(place.planned) + n)
                guard VirtioBlock.write(target, from: part.span) else { return false }
            }
        }
        if start != 0 { store.saved[i].mirrored = place.first == place.planned }
        return ~digest == place.crc
    }

    private var inactive: UInt64 { bank == 1 ? Self.secondBank : 1 }
    var staged: Int? { store.staged }

    // Read complete blocks for staged data so a subsequent short read or
    // partial overwrite cannot conceal damage. Cold runs have already been
    // authenticated in full by load(). Keep all DMA within the final sector.
    private func readBlock(_ i: Int, _ block: Int, _ length: Int, _ data: inout Block) -> Bool {
        #if NATIVE_DISK
        if NativeDesktop.active {
            var part = data.mutableSpan._consumingExtracting(0..<length)
            return NativeDesktop.read(i, at: block * Self.slotBytes, into: &part)
        }
        #endif
        let pending = staged == i
        let first = pending ? 0 : Int(store.saved[i].first)
        let source = Self.location(pending ? inactive : bank, first + block)
        var part = data.mutableSpan._consumingExtracting(0..<((length + 511) & ~511))
        guard VirtioBlock.read(source, into: &part) else { return false }
        return !pending || Self.crc(part.span.extracting(0..<length)) == store.sums[block]
    }

    // A sendfile or copy_file_range cursor may resume in the middle of
    // a block. Only the caller's requested suffix may reach the socket.
    func window(_ i: Int, size: Int, at offset: Int, count: Int,
                _ body: (Span<UInt8>) -> ResultCode) -> ResultCode {
        guard offset < size && count > 0 else { return .value(0) }
        let n = offset / Self.slotBytes
        let first = offset % Self.slotBytes
        let length = min(Self.slotBytes, size - n * Self.slotBytes)
        var block = Block(repeating: 0)
        guard readBlock(i, n, length, &block) else { return .error(5) }
        let end = first + min(length - first, count)
        return body(block.span.extracting(first..<end))
    }

    // Use an inout borrow through copyout. A by-value capture here may
    // copy the entire file cache metadata into the kernel stack.
    mutating func readRun(_ i: Int, size: Int, at offset: Int, into output: inout MutableSpan<UInt8>) -> Bool {
        guard offset >= 0, output.count <= size - offset else { return false }
        var block = Block(repeating: 0)
        var done = 0
        while done < output.count {
            let position = offset + done
            let n = position / Self.slotBytes
            let start = position % Self.slotBytes
            let length = min(Self.slotBytes, size - n * Self.slotBytes)
            guard readBlock(i, n, length, &block) else { return false }
            let copy = min(length - start, output.count - done)
            for j in 0..<copy { output[done + j] = block[start + j] }
            done += copy
        }
        return true
    }

    private mutating func space(_ i: Int, _ delta: Int, _ files: inout Files) -> Bool {
        #if NATIVE_DISK
        // Only snapshot media allocates one slot for every logical 64 KiB.
        // Native filesystems allocate their own extents during writeback.
        if NativeDesktop.active { return true }
        #endif
        if store.used + delta > Self.blockCount {
            for j in active where j != i && files[j].size > 0 && files[j].reusable(j) { discard(j, &files) }
        }
        return store.used + delta <= Self.blockCount
    }

    // Build a complete private prefix once. Subsequent appends and random
    // overwrites touch only affected blocks. On any device error the caller
    // latches EIO and no part of this bank becomes the next generation.
    mutating func stream(_ i: Int, size: Int, at offset: Int, input: Span<UInt8>,
                         _ files: inout Files, _ bytes: borrowing Payload) -> UInt64? {
        let old = files[i].size
        let delta = PackagePool.count(size) - PackagePool.count(old)
        guard Self.expanded, mounted, size > 0, size <= Self.maxFileSize,
              offset >= 0, input.count <= size - offset, staged == nil || staged == i else { return 22 }
        if files[i].pinned(i) { return 16 }
        guard space(i, delta, &files) else { return 28 }
        #if NATIVE_DISK
        if NativeDesktop.active {
            if files[i].extent >= 0 {
                // A closed mapping can still own dirty pages. Collect them
                // before discarding the resident extent for a streamed write.
                collectMappings()
                guard NativeDesktop.commit(files.span, active, bytes, &pool) else { return 5 }
            }
            guard NativeDesktop.stream(i, size: size, offset: offset, input: input) else { return 5 }
            pool.release(i, files[i].run)
            files[i].extent = -1
            files[i].size = size
            changed(i)
            return nil
        }
        #endif
        let initial = staged == nil
        if initial {
            let invalid = Sector(repeating: 0)
            guard VirtioBlock.write(inactive, from: invalid.span), VirtioBlock.flush() else { return 5 }
        }
        let first = initial ? 0 : min(offset, old) / Self.slotBytes
        let end = !initial && old == size ? offset + input.count : size
        let cold = initial && files[i].extent < 0
        var sourceDigest = UInt32.max
        var buffer = Block(repeating: 0)
        for n in first..<PackagePool.count(end) {
            let base = n * Self.slotBytes
            let length = min(Self.slotBytes, size - base)
            let previous = min(Self.slotBytes, max(0, old - base))
            let from = max(offset, base)
            let to = min(offset + input.count, base + length)
            if previous > 0 && (cold || from > base || to < base + min(previous, length)) {
                if files[i].extent >= 0 {
                    let origin = Self.offset(files[i].backing(i)) + base
                    bytes.withBytes(origin..<(origin + previous)) { data in
                        for j in 0..<previous { buffer[j] = data[j] }
                    }
                } else {
                    guard readBlock(i, n, previous, &buffer) else { return 5 }
                    if cold {
                        sourceDigest = Self.fold(sourceDigest, UInt32(Self.crc(buffer.span.extracting(0..<previous))))
                    }
                }
            }
            if previous < length {
                for j in previous..<length { buffer[j] = 0 }
            }
            if from < to {
                for j in from..<to { buffer[j - base] = input[j - offset] }
            }
            let rounded = (length + 511) & ~511
            for j in length..<rounded { buffer[j] = 0 }
            store.sums[n] = UInt32(Self.crc(buffer.span.extracting(0..<length)))
            guard VirtioBlock.write(Self.location(inactive, n),
                                    from: buffer.span.extracting(0..<rounded)) else { return 5 }
        }
        if cold && size >= old && ~sourceDigest != store.saved[i].crc { return 5 }
        if initial { pool.release(i, files[i].run) }
        files[i].extent = -1
        files[i].size = size
        store.staged = i
        store.overwritten = max(store.overwritten, PackagePool.count(size))
        store.used += delta
        changed(i)
        return nil
    }

    private var snapshotStorage: Bool {
        #if NATIVE_DISK
        return !NativeDesktop.active
        #else
        return true
        #endif
    }

    mutating func discard(_ i: Int, _ files: inout Files) {
        if Self.expanded && snapshotStorage {
            if staged == i { store.staged = nil }
            store.used -= PackagePool.count(files[i].size)
            store.forget(i)
        }
        pool.release(i, files[i].run)
        files[i].extent = 0
        files[i].size = 0
    }

    mutating func resize(_ i: Int, _ size: Int, _ files: inout Files, _ bytes: borrowing Payload) -> UInt64? {
        if !Self.expanded { return pool.resize(i, size, &files, bytes) }
        let old = files[i].size
        let delta = PackagePool.count(size) - PackagePool.count(old)
        guard space(i, delta, &files) else { return 28 }
        if size == 0 {
            discard(i, &files)
            return nil
        }
        guard staged != i, old <= Self.capacity, size <= Self.capacity else { return 28 }
        if files[i].extent < 0 {
            files[i].size = 0
            files[i].extent = 0
            let result = pool.resize(i, old, &files, bytes)
            files[i].size = old
            if let result { files[i].extent = -1; return result }
            #if NATIVE_DISK
            let restored = NativeDesktop.active
                ? NativeDesktop.fill(i, size: old, at: Self.offset(files[i].backing(i)), bytes)
                : transfer(i, old, caching: files[i].extent, bytes)
            #else
            let restored = transfer(i, old, caching: files[i].extent, bytes)
            #endif
            #if NATIVE_DISK
            if NativeDesktop.active && restored {
                for block in files[i].run { pool.blocks[block].dirtyPages = 0 }
            }
            #endif
            guard restored else {
                pool.release(i, files[i].run)
                files[i].extent = -1
                return 5
            }
        }
        if let error = pool.resize(i, size, &files, bytes) { return error }
        if snapshotStorage { store.used += delta }
        return nil
    }

    mutating func evict(_ keep: Int, _ files: inout Files) {
        // Caller just completed a durability barrier. Never evict unnamed
        // open files or frames still mapped in a process.
        for i in active where i != keep && files[i].size != 0 && files[i].extent >= 0 {
            if files[i].reusable(i) { discard(i, &files); continue }
            if files[i].name.count == 0 || files[i].pinned(i) || quotaFile(i) { continue }
            pool.release(i, files[i].run)
            files[i].extent = -1
        }
    }
    #endif

    mutating func commit(_ files: borrowing Files, _ bytes: borrowing Payload) -> Bool {
        if !dirty { return true }
        guard mounted, generation < UInt64.max else { return false }
        #if NATIVE_DISK && PACKAGES && XFCE
        if NativeDesktop.active {
            guard NativeDesktop.commit(files.span, active, bytes, &pool) else { return false }
            dirty = false
            return true
        }
        #endif
        // Indexing a borrowed InlineArray directly can copy the complete
        // file table on every access under Embedded Swift. Take one span.
        let entries = files.span
        let start: UInt64 = bank == 1 ? Self.secondBank : 1
        var header = Sector(repeating: 0)
        // Invalidate the older bank first. The active bank is never modified.
        guard VirtioBlock.write(start, from: header.span), VirtioBlock.flush() else { return false }
        var directory = Directory(repeating: 0)
        var block = Block(repeating: 0)
        #if PACKAGES && XFCE
        let candidates = active
        let bit: UInt8 = start == 1 ? 1 : 2
        var last = candidates.upperBound
        while last > candidates.lowerBound && entries[last - 1].name.count == 0 { last -= 1 }
        let directoryLength = max(1, last - candidates.lowerBound) * 512
        if Self.expanded {
            // Growing a short last chunk into a full one or trimming a
            // suffix requires fresh zeroed padding, even across sparse gaps.
            for j in 0..<parts.count {
                let n = min(directory.count, max(0, directoryLength - j * directory.count))
                if n != parts[j].length { parts[j] = DirectoryPart(length: n) }
            }
            let incremental = updateLayout(entries, candidates, bit)
            store.mapped = false
            if !incremental {
                guard store.plan(entries, candidates, Self.blockCount) else { return false }
                store.occupied = PackageStore.Space()
            }
            var cursor = candidates.lowerBound
            while let i = nextRecord(&cursor, candidates.upperBound, skipping: incremental ? bit : 0) {
                let item = entries[i]
                guard PackageStore.live(item) else {
                    if !incremental { store.forget(i) }
                    continue
                }
                if !incremental && !store.occupied.take(Int(store.saved[i].planned),
                    PackagePool.count(item.size), Self.blockCount) { return false }
                if store.saved[i].first != store.saved[i].planned { invalidateDirectory(i) }
                if staged == i {
                    guard store.saved[i].planned == 0 else { return false }
                    var sum = UInt32.max
                    for b in 0..<PackagePool.count(item.size) { sum = Self.fold(sum, store.sums[b]) }
                    store.saved[i].crc = ~sum
                    store.saved[i].mirrored = false
                } else {
                    // Prefix writes can destroy a mirror even after a
                    // truncate or unlink frees the staging reservation.
                    if store.saved[i].first < store.overwritten {
                        invalidateDirectory(i)
                        store.saved[i].mirrored = false
                        for b in item.run { pool.blocks[b].banks &= ~bit }
                    }
                    if item.name.count == 0, !transfer(i, item.size, caching: -1, bytes, to: start) { return false }
                }
            }
        }
        #else
        let candidates = Self.slots
        let directoryLength = directory.count
        #endif
        #if PACKAGES && XFCE
        var directoryCRC: UInt64 = 0
        var pos = 0
        #else
        let pos = 0
        #endif
        var cursor = candidates.lowerBound
        while cursor < candidates.upperBound {
            let i = cursor
            cursor += 1
            let absolute = (i - Self.slots.lowerBound) * 512
            #if PACKAGES && XFCE
            if absolute >= directoryLength { break }
            if absolute - pos == directory.count {
                guard let crc = writeDirectory(directory.span, to: start, at: pos, after: directoryCRC) else { return false }
                directoryCRC = crc
                pos += directory.count
                if !Self.expanded || parts[pos / directory.count].banks & bit == 0 {
                    directory = Directory(repeating: 0)
                }
            }
            if Self.expanded && parts[pos / directory.count].banks & bit != 0 {
                cursor = i + directory.count / 512
                continue
            }
            #endif
            let item = entries[i]
            if item.name.count == 0 { continue }
            let backing = item.backing(i)
            let kind: UInt8 = item.isDirectory ? 1 : item.isSymlink ? 2 : item.linked != nil ? 3 : 0
            guard item.attributes.uid < UInt32.max, item.attributes.gid < UInt32.max,
                  (1...255).contains(item.name.count), !(item.isDirectory && item.isSymlink),
                  item.size >= 0, Self.valid(kind: kind, mode: item.attributes.mode, size: UInt64(item.size), backing: backing)
            else { return false }
            let offset = absolute - pos
            directory[offset] = UInt8(item.name.count)
            #if PACKAGES && XFCE
            if let target = item.linked {
                guard Self.slots.contains(target), entries[target].name.count > 0,
                      entries[target].linked == nil, !entries[target].isDirectory,
                      !entries[target].isSymlink else { return false }
                var fields = directory.mutableSpan
                fields.storeWord(UInt64(target), at: offset + 56)
            }
            if item.size > 0 {
                var fields = directory.mutableSpan
                fields.storeWord(Self.expanded ? UInt64(store.saved[i].planned) : UInt64(item.extent), at: offset + 48)
            }
            #endif
            #if PACKAGES
            if item.parent <= -7 {
                let dir = -7 - item.parent
                let name = item.name.bytes.span.extracting(0..<item.name.count)
                guard Self.overlayParent(dir, child: name, kind: kind) == item.parent,
                      BaseImage.path(dir, { path in
                          directory[offset + 3] = UInt8(path.count)
                          for j in 0..<path.count { directory[offset + 384 + j] = path[j] }
                          return true
                      }) == true else { return false }
            } else if item.parent != -4 {
                guard Self.slots.contains(item.parent) else { return false }
                directory[offset + 1] = UInt8(truncatingIfNeeded: item.parent)
                directory[offset + 4] = UInt8(truncatingIfNeeded: item.parent >> 8)
                directory[offset + 5] = UInt8(item.parent >> 16)
            }
            #else
            guard item.parent == -4 || Self.slots.contains(item.parent) else { return false }
            directory[offset + 1] = item.parent == -4 ? 0 : UInt8(item.parent)
            #endif
            directory[offset + 2] = kind
            directory[offset + 6] = UInt8(truncatingIfNeeded: item.userFlags)
            directory[offset + 7] = UInt8(item.userFlags >> 8)
            for j in 0..<item.name.count { directory[offset + 64 + j] = item.name.bytes[j] }
            var record = directory.mutableSpan
            record.storeWord(item.attributes.mode, at: offset + 8)
            record.storeWord(item.attributes.uid, at: offset + 16)
            record.storeWord(item.attributes.gid, at: offset + 24)
            record.storeWord(UInt64(item.size), at: offset + 32)
            #if PACKAGES
            // The name ends before byte 320 even for NAME_MAX.
            record.storeWord(item.times.access.seconds, at: offset + 320)
            record.storeWord(item.times.access.nanos, at: offset + 328)
            record.storeWord(item.times.modified.seconds, at: offset + 336)
            record.storeWord(item.times.modified.nanos, at: offset + 344)
            record.storeWord(item.times.changed.seconds, at: offset + 352)
            record.storeWord(item.times.changed.nanos, at: offset + 360)
            record.storeWord(item.times.birth.seconds, at: offset + 368)
            record.storeWord(item.times.birth.nanos, at: offset + 376)
            #endif
            if item.size == 0 { continue }
            #if PACKAGES && XFCE
            if item.extent < 0 {
                if staged != i, !transfer(i, item.size, caching: -1, bytes, to: start) { return false }
                record.storeWord(UInt64(store.saved[i].crc), at: offset + 40)
                continue
            }
            let destination = Self.expanded ? Int(store.saved[i].planned) : item.extent
            let moved = Self.expanded && store.saved[i].planned != store.saved[i].first
            var mirrored = !moved
            var digest = UInt32.max
            var remaining = item.size
            for b in item.run {
                let size = min(remaining, block.count)
                guard pool.blocks[b].owner == i else { return false }
                if moved || pool.blocks[b].length != size { pool.blocks[b].banks = 0 }
                if pool.blocks[b].banks & (3 ^ bit) == 0 { mirrored = false }
                let outputSector = Self.location(start, destination + b - item.extent)
                if pool.blocks[b].banks & bit == 0 {
                    let base = Self.offset(Self.fileCount + b)
                    let sum = bytes.withBytes(base..<(base + size)) { data -> UInt32? in
                        if kind == 2 && !Self.validLink(data) { return nil }
                        if size % 512 == 0 {
                            guard VirtioBlock.write(outputSector, from: data) else { return nil }
                        } else {
                            let rounded = (size + 511) & ~511
                            for j in 0..<size { block[j] = data[j] }
                            for j in size..<rounded { block[j] = 0 }
                            guard VirtioBlock.write(outputSector,
                                                    from: block.span.extracting(0..<rounded)) else { return nil }
                        }
                        return UInt32(Self.crc(data))
                    }
                    guard let sum else { return false }
                    pool.blocks[b].length = UInt32(size)
                    pool.blocks[b].checksum = sum
                }
                digest = Self.fold(digest, pool.blocks[b].checksum)
                remaining -= size
            }
            if Self.expanded {
                store.saved[i].crc = ~digest
                store.saved[i].mirrored = mirrored
            }
            record.storeWord(UInt64(~digest), at: offset + 40)
            #else
            #if PACKAGES
            let n = i - Self.slots.lowerBound
            let bit: UInt8 = start == 1 ? 1 : 2
            if copies[n].banks & bit != 0 && copies[n].size == item.size {
                record.storeWord(copies[n].checksum, at: offset + 40)
                continue
            }
            #endif
            let checksum = Self.contents(bytes, backing, item.size) { data -> UInt64? in
                if kind == 2 && !Self.validLink(data) { return nil }
                var cursor = 0
                while cursor < data.count {
                    let n = min(block.count, data.count - cursor)
                    let rounded = (n + 511) & ~511
                    for j in 0..<n { block[j] = data[cursor + j] }
                    for j in n..<rounded { block[j] = 0 }
                    guard VirtioBlock.write(Self.sector(start, backing) + UInt64(cursor / 512),
                                            from: block.span.extracting(0..<rounded)) else { return nil }
                    cursor += n
                }
                return Self.crc(data)
            }
            guard let checksum else { return false }
            record.storeWord(checksum, at: offset + 40)
            #if PACKAGES
            if copies[n].size != item.size { copies[n].banks = 0 }
            copies[n].size = item.size
            copies[n].checksum = checksum
            #endif
            #endif
        }
        let tail = directory.span.extracting(0..<(directoryLength - pos))
        #if PACKAGES && XFCE
        guard let checksum = writeDirectory(tail, to: start, at: pos, after: directoryCRC),
              VirtioBlock.flush() else { return false }
        #else
        guard VirtioBlock.write(start + 1, from: tail), VirtioBlock.flush() else { return false }
        let checksum = Self.crc(tail)
        #endif
        let magic = Self.magic.utf8Span.span
        for i in 0..<8 { header[i] = magic[i] }
        #if PACKAGES && XFCE
        if Self.expanded { header[7] = 55 } // SBSDBNK7
        #endif
        var fields = header.mutableSpan
        fields.storeWord(generation + 1, at: 8)
        #if PACKAGES && XFCE
        fields.storeWord(checksum | UInt64(directoryLength / 512) << 32, at: 16)
        #else
        fields.storeWord(checksum, at: 16)
        #endif
        fields.storeWord(Self.crc(fields.span.extracting(0..<24)), at: 24)
        guard VirtioBlock.write(start, from: header.span), VirtioBlock.flush() else { return false }
        #if PACKAGES
        // Only a flushed bank can be reused. The other bank stays intact
        // even when the final header write fails.
        let flushed: UInt8 = start == 1 ? 1 : 2
        #if XFCE
        store.staged = nil
        store.overwritten = 0
        cursor = candidates.lowerBound
        while let i = nextRecord(&cursor, candidates.upperBound, skipping: Self.expanded ? bit : 0) {
            let item = entries[i]
            guard item.name.count > 0 || (Self.expanded && PackageStore.live(item)) else { continue }
            if Self.expanded {
                store.saved[i].first = store.saved[i].planned
                store.saved[i].count = UInt32(PackagePool.count(item.size))
            }
            for b in item.run { pool.blocks[b].banks |= flushed }
        }
        if Self.expanded {
            store.mapped = true
            for j in 0..<PackagePool.count(directoryLength) { parts[j].banks |= flushed }
        }
        #else
        for i in Self.slots {
            let n = i - Self.slots.lowerBound
            let size = entries[i].size
            if entries[i].name.count == 0 || size == 0 { copies[n].banks = 0 }
            else { copies[n].banks |= flushed }
        }
        #endif
        #endif
        generation += 1
        bank = start
        dirty = false
        return true
    }
}
#endif
