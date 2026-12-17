#if STORAGE
// Two complete snapshots occupy disjoint halves of a dedicated drive.
// Sector zero is immutable. Device and RAM addresses derive only from
// the selected format, slot number and a checked byte count.
struct DataVolume {
    #if PACKAGES && XFCE
    typealias Files = InlineArray<8320, TemporaryFile>
    typealias Payload = PackagePayload
    static let slotBytes = 65536
    static let temporaryBytes = 131072
    static let fileCount = 8320
    static let extents = fileCount..<(fileCount + 11776)
    static let extentBytes = slotBytes
    static let extentBase = 16 << 20
    static let capacity = extents.count * slotBytes
    static let sectors: UInt64 = 3145728
    private typealias Directory = InlineArray<65536, UInt8>
    static let slots = 32..<8224
    private static let identity = "SwiftBSD Data v3"
    private static let magic = "SBSDBNK6"
    private static let pooledMagic = "SBSDBNK5"
    private static let smallMagic = "SBSDBNK4"
    private static let legacyMagic = "SBSDBNK3"
    private static let legacyCount = 320
    private var end = slots.lowerBound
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
    private static let secondBank = sectors / 2 + 1
    private typealias Sector = InlineArray<512, UInt8>
    private typealias Block = InlineArray<65536, UInt8>
    private var bank: UInt64 = 0
    private var generation: UInt64 = 0
    var mounted: Bool { generation != 0 }
    #if PACKAGES
    private(set) var dirty = false
    #if XFCE
    mutating func changed(_ index: Int) {
        precondition(Self.slots.contains(index))
        end = max(end, index + 1)
        dirty = true
    }

    mutating func collectMappings() {
        for i in 0..<pool.blocks.count where UserSpace.needsFileSync(Self.fileCount + i) {
            pool.blocks[i].banks = 0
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
        return bank + UInt64(1 + slots.count) + UInt64((offset(index) - extentBase) / 512)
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
        guard extents.contains(backing), size <= capacity,
              size <= (extents.upperBound - backing) * slotBytes else { return false }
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

    private static func crc(_ data: Span<UInt8>, after checksum: UInt64 = 0) -> UInt64 {
        var n = ~UInt32(checksum)
        for i in 0..<data.count { n = (n >> 8) ^ table[Int((n ^ UInt32(data[i])) & 255)] }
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
        if tag.equals(legacyMagic) && count == 0 { records = legacyCount }
        else {
            if tag.equals(smallMagic) { records = 2048 }
            else if tag.equals(magic) { records = slots.count }
            else if tag.equals(pooledMagic) { records = slots.count }
            else { return (0, 0, 0) }
            guard count > 0 && count <= records else { return (0, 0, 0) }
        }
        #else
        guard tag.equals(magic) else { return (0, 0, 0) }
        let records = slots.count
        #endif
        return (header.span.littleWord(at: 8), checksum, records)
    }

    mutating func mount(_ files: inout Files, _ bytes: inout Payload) -> Bool {
        var identity = Sector(repeating: 0)
        var buffer = identity.mutableSpan
        guard !mounted, VirtioBlock.start(), VirtioBlock.sectors == Self.sectors,
              VirtioBlock.read(0, into: &buffer),
              identity.span.extracting(0..<16).equals(Self.identity),
              identity.span.littleWord(at: 16) == VirtioBlock.sectors else { return false }
        for i in 24..<512 where identity[i] != 0 { return false }
        let first = Self.header(1)
        let second = Self.header(Self.secondBank)
        for attempt in 0..<2 {
            let newerFirst = first.generation >= second.generation
            let left = (attempt == 0) == newerFirst
            let candidate = left ? first : second
            let start: UInt64 = left ? 1 : Self.secondBank
            for i in Self.slots { files[i] = TemporaryFile() }
            if candidate.generation > 0, Self.load(start, candidate.checksum, candidate.records, &files, &bytes) {
                #if PACKAGES && XFCE
                for i in Self.slots where files[i].name.count != 0 {
                    end = i + 1
                    pool.claim(i, files[i].run)
                }
                #endif
                bank = start
                generation = candidate.generation
                return true
            }
        }
        for i in Self.slots { files[i] = TemporaryFile() }
        return false
    }

    #if PACKAGES && XFCE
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
        for i in 0..<a.count where a[i] != b[i] { return false }
        return true
    }

    #if XFCE
    // Rebuild from validated names on mount. A chain stores only slot
    // numbers, never pointers or user-provided links. Zero terminates it.
    // The complete name and parent on the inode disambiguate collisions.
    struct NameIndex {
        private var heads = InlineArray<8192, UInt16>(repeating: 0)
        private var next = InlineArray<8224, UInt16>(repeating: 0)

        private static func bucket(_ parent: Int, _ name: Span<UInt8>) -> Int {
            var hash = UInt32(truncatingIfNeeded: parent) &* 16777619
            for i in 0..<name.count { hash = (hash ^ UInt32(name[i])) &* 16777619 }
            return Int((hash ^ (hash >> 16)) & 8191)
        }

        private static func bucket(_ file: borrowing TemporaryFile) -> Int {
            bucket(file.parent, file.name.bytes.span.extracting(0..<file.name.count))
        }

        func lookup(_ parent: Int, _ name: Span<UInt8>, _ files: Span<TemporaryFile>) -> Int? {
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

        mutating func insert(_ i: Int, _ files: Span<TemporaryFile>) {
            let key = Self.bucket(files[i])
            next[i] = heads[key]
            heads[key] = UInt16(i)
        }

        mutating func remove(_ i: Int, _ files: Span<TemporaryFile>) {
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

    static func localParent(_ index: Int) -> Int? {
        let allowed = BaseImage.path(index) { path in
            path.count >= 10 && path.count <= 128 &&
            path.extracting(0..<10).equals("/usr/local") && (path.count == 10 || path[10] == 47)
        }
        return allowed == true ? -7 - index : nil
    }
    #endif

    // A package hook may append to the guest's list of login shells.
    // Permit precisely this existing regular file, never a directory or
    // symlink. All other overlays remain confined to new /usr/local names.
    private static func overlayParent(_ parent: Int, child: Span<UInt8>, kind: UInt8) -> Int? {
        if kind == 0, child.equals("shells"), BaseImage.path(parent, { $0.equals("/etc") }) == true,
           let index = BaseImage.lookup(parent, child), BaseImage.stat(index)?.mode == 0o100644 {
            return -7 - parent
        }
        #if XFCE
        return localParent(parent)
        #else
        return nil
        #endif
    }

    private static func restoreParent(_ path: Span<UInt8>, child: Span<UInt8>, kind: UInt8) -> Int? {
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
            // Only leaves can be replaced. Never hide a built-in directory.
            guard kind != 1, let info = BaseImage.stat(base), info.mode & 0o170000 != 0o040000 else { return nil }
        }
        return overlayParent(parent, child: child, kind: kind)
    }
    #endif

    private static func load(_ start: UInt64, _ checksum: UInt64, _ records: Int, _ files: inout Files,
                             _ bytes: inout Payload) -> Bool {
        var directory = Directory(repeating: 0)
        #if PACKAGES && XFCE
        let legacy = checksum >> 32 == 0
        let count = legacy ? legacyCount : Int(checksum >> 32)
        var occupied = InlineArray<11776, Bool>(repeating: false)
        var seen = NameIndex()
        #else
        let count = slots.count
        #endif
        // Stream the directory in bounded chunks. Its size on disk
        // must not determine the kernel stack required by mount or sync.
        var directoryCRC: UInt64 = 0
        var block = Block(repeating: 0)
        for i in slots.lowerBound..<(slots.lowerBound + count) {
            let pos = (i - slots.lowerBound) * 512
            let offset = pos % directory.count
            if offset == 0 {
                let n = min(directory.count, count * 512 - pos)
                var part = directory.mutableSpan._consumingExtracting(0..<n)
                guard VirtioBlock.read(start + 1 + UInt64(pos / 512), into: &part) else { return false }
                directoryCRC = crc(part.span, after: directoryCRC)
            }
            let record = directory.span.extracting(offset..<(offset + 512))
            let length = Int(record[0])
            if length == 0 { continue }
            #if PACKAGES && XFCE
            let parent = Int(record[1]) | (Int(record[4]) << 8)
            #else
            let parent = Int(record[1])
            #endif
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
                    files[i].extent = (i - slots.lowerBound) * 32
                } else {
                    guard extent <= 6, size > 2 << 20 && size <= 16 << 20 else { return false }
                    files[i].extent = 10240 + (extent - 1) * 256
                }
            } else {
                let extent = record.littleWord(at: 48)
                guard record[5] == 0, extent < extents.count, size != 0 || extent == 0 else { return false }
                files[i].extent = Int(extent)
            }
            #endif
            let backing = files[i].backing(i)
            guard valid(kind: record[2], mode: mode, size: size, backing: backing),
                  uid < UInt32.max, gid < UInt32.max,
                  length != 1 || name.bytes[0] != 46,
                  length != 2 || name.bytes[0] != 46 || name.bytes[1] != 46 else { return false }
            for n in 0..<length where name.bytes[n] == 0 || name.bytes[n] == 47 { return false }
            let parentIndex: Int
            #if PACKAGES
            let pathLength = Int(record[3])
            if pathLength > 0 {
                guard parent == 0, pathLength <= 128,
                      let ref = restoreParent(record.extracting(384..<(384 + pathLength)),
                                              child: record.extracting(64..<(64 + length)),
                                              kind: record[2]) else { return false }
                parentIndex = ref
            } else {
                guard parent == 0 || slots.contains(parent) else { return false }
                parentIndex = parent == 0 ? -4 : parent
            }
            #else
            guard parent == 0 || slots.contains(parent) else { return false }
            parentIndex = parent == 0 ? -4 : parent
            #endif
            #if PACKAGES && XFCE
            guard seen.lookup(parentIndex, name.bytes.span.extracting(0..<length), files.span) == nil else { return false }
            #else
            for j in slots.lowerBound..<i where files[j].parent == parentIndex && files[j].name.count == length {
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
                guard records == slots.count, target >= slots.lowerBound, target < slots.lowerBound + count else { return false }
                files[i].linked = Int(target)
            }
            seen.insert(i, files.span)
            #endif
            files[i].isDirectory = record[2] == 1
            files[i].isSymlink = record[2] == 2
            files[i].attributes = FilePermissions(uid: uid, gid: gid, mode: mode)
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
                for b in files[i].run {
                    guard !occupied[b] else { return false }
                    occupied[b] = true
                }
                let source = start + UInt64(1 + records + files[i].extent * (slotBytes / 512))
                var digest = UInt32.max
                #else
                let source = sector(start, backing)
                #endif
                var cursor = 0
                while cursor < Int(size) {
                    let n = min(block.count, Int(size) - cursor)
                    let rounded = (n + 511) & ~511
                    var chunk = block.mutableSpan._consumingExtracting(0..<rounded)
                    guard VirtioBlock.read(source + UInt64(cursor / 512), into: &chunk) else { return false }
                    #if PACKAGES && XFCE
                    let data = block.span.extracting(0..<n)
                    bytes.store(data, at: base + cursor)
                    if !legacy { digest = fold(digest, UInt32(crc(data))) }
                    #else
                    for j in 0..<n { bytes[base + cursor + j] = chunk[j] }
                    #endif
                    cursor += n
                }
                let checked = contents(bytes, backing, Int(size)) { data in
                    #if PACKAGES && XFCE
                    let sum = legacy ? crc(data) : UInt64(~digest)
                    #else
                    let sum = crc(data)
                    #endif
                    return sum == record.littleWord(at: 40) && (record[2] != 2 || validLink(data))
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
        for i in slots where files[i].name.count > 0 {
            #if PACKAGES && XFCE
            if let target = files[i].linked {
                guard files[target].name.count > 0 && files[target].linked == nil &&
                      !files[target].isDirectory && !files[target].isSymlink else { return false }
                files[target].aliases += 1
            }
            #endif
            var parent = files[i].parent
            var remaining = slots.count
            while parent != -4 {
                #if PACKAGES
                if parent <= -7 { break } // resolved and validated above
                #endif
                guard remaining > 0, slots.contains(parent), files[parent].isDirectory else { return false }
                remaining -= 1
                parent = files[parent].parent
            }
        }
        return true
    }

    mutating func commit(_ files: borrowing Files, _ bytes: borrowing Payload) -> Bool {
        if !dirty { return true }
        guard mounted, generation < UInt64.max else { return false }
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
        var directoryLength = 512
        #else
        let candidates = Self.slots
        let directoryLength = directory.count
        #endif
        var directoryCRC: UInt64 = 0
        var pos = 0
        for i in candidates where entries[i].name.count > 0 {
            let item = entries[i]
            let backing = item.backing(i)
            let kind: UInt8 = item.isDirectory ? 1 : item.isSymlink ? 2 : item.linked != nil ? 3 : 0
            guard item.attributes.uid < UInt32.max, item.attributes.gid < UInt32.max,
                  (1...255).contains(item.name.count), !(item.isDirectory && item.isSymlink),
                  item.size >= 0, Self.valid(kind: kind, mode: item.attributes.mode, size: UInt64(item.size), backing: backing)
            else { return false }
            let absolute = (i - Self.slots.lowerBound) * 512
            while absolute - pos >= directory.count {
                guard VirtioBlock.write(start + 1 + UInt64(pos / 512), from: directory.span) else { return false }
                directoryCRC = Self.crc(directory.span, after: directoryCRC)
                pos += directory.count
                directory = Directory(repeating: 0)
            }
            let offset = absolute - pos
            directory[offset] = UInt8(item.name.count)
            #if PACKAGES && XFCE
            directoryLength = absolute + 512
            if let target = item.linked {
                guard Self.slots.contains(target), entries[target].name.count > 0,
                      entries[target].linked == nil, !entries[target].isDirectory,
                      !entries[target].isSymlink else { return false }
                var fields = directory.mutableSpan
                fields.storeWord(UInt64(target), at: offset + 56)
            }
            if item.size > 0 {
                var fields = directory.mutableSpan
                fields.storeWord(UInt64(item.extent), at: offset + 48)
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
                directory[offset + 4] = UInt8(item.parent >> 8)
            }
            #else
            guard item.parent == -4 || Self.slots.contains(item.parent) else { return false }
            directory[offset + 1] = item.parent == -4 ? 0 : UInt8(item.parent)
            #endif
            directory[offset + 2] = kind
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
            var digest = UInt32.max
            var remaining = item.size
            for b in item.run {
                let size = min(remaining, block.count)
                guard pool.blocks[b].owner == i else { return false }
                if pool.blocks[b].length != size { pool.blocks[b].banks = 0 }
                if pool.blocks[b].banks & bit == 0 {
                    let base = Self.offset(Self.fileCount + b)
                    let sum = bytes.withBytes(base..<(base + size)) { data -> UInt32? in
                        if kind == 2 && !Self.validLink(data) { return nil }
                        if size % 512 == 0 {
                            guard VirtioBlock.write(Self.sector(start, Self.fileCount + b), from: data) else { return nil }
                        } else {
                            let rounded = (size + 511) & ~511
                            for j in 0..<size { block[j] = data[j] }
                            for j in size..<rounded { block[j] = 0 }
                            guard VirtioBlock.write(Self.sector(start, Self.fileCount + b),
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
        guard VirtioBlock.write(start + 1 + UInt64(pos / 512), from: tail),
              VirtioBlock.flush() else { return false }
        let checksum = Self.crc(tail, after: directoryCRC)
        let magic = Self.magic.utf8Span.span
        for i in 0..<8 { header[i] = magic[i] }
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
        for i in candidates where entries[i].name.count > 0 {
            for b in entries[i].run { pool.blocks[b].banks |= flushed }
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
