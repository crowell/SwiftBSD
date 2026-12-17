#if STORAGE
// Two complete snapshots occupy disjoint halves of a dedicated drive.
// Sector zero is immutable. Device and RAM addresses derive only from
// the selected format, slot number and a checked byte count.
struct DataVolume {
    #if PACKAGES && XFCE
    typealias Files = InlineArray<448, TemporaryFile>
    typealias Payload = PackagePayload
    static let slotBytes = 2 << 20
    static let temporaryBytes = 131072
    static let fileCount = 448
    // v3 keeps all original slot addresses. Six large payloads fit in
    // previously unused space at the end of *each* bank. Their indices
    // are distinct from all ordinary (including volatile) file indices.
    static let extents = fileCount..<(fileCount + 6)
    static let extentBytes = 16 << 20
    static let extentBase = (16 << 20) + slots.count * slotBytes
    static let sectors: UInt64 = 3145728
    private typealias Directory = InlineArray<163840, UInt8>
    static let slots = 32..<352
    private static let identity = "SwiftBSD Data v3"
    private static let magic = "SBSDBNK3"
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
    // Which banks have received this slot since its last modification?
    // The cache starts empty even on a successful mount. Only the sector
    // payload is reusable. Every commit still publishes a full directory.
    private struct Copy {
        var banks: UInt8 = 0
        var size = 0
        var checksum: UInt64 = 0
    }
    #if XFCE
    private var copies = InlineArray<320, Copy>(repeating: Copy())
    #else
    private var copies = InlineArray<128, Copy>(repeating: Copy())
    #endif

    mutating func changed(_ index: Int) {
        precondition(Self.slots.contains(index))
        copies[index - Self.slots.lowerBound].banks = 0
        dirty = true
    }
    #else
    var dirty = false
    #endif

    // Disk payloads start after the 32 volatile 64 KiB slots in RAM.
    static func offset(_ index: Int) -> Int {
        #if PACKAGES && XFCE
        if extents.contains(index) {
            return extentBase + (index - extents.lowerBound) * extentBytes
        }
        #endif
        precondition(slots.contains(index))
        #if XFCE && PACKAGES
        return (16 << 20) + (index - slots.lowerBound) * slotBytes
        #else
        return (2 << 20) + (index - slots.lowerBound) * slotBytes
        #endif
    }

    private static func sector(_ bank: UInt64, _ index: Int) -> UInt64 {
        #if PACKAGES && XFCE
        return bank + UInt64(1 + slots.count) + UInt64((offset(index) - (16 << 20)) / 512)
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
        if extents.contains(backing) {
            return kind == 0 && mode <= 0o777 && size > slotBytes && size <= extentBytes
        }
        #endif
        guard slots.contains(backing) else { return false }
        return switch kind {
        case 0: mode <= 0o777 && size <= slotBytes
        case 1: mode <= 0o1777 && size == 0
        case 2: links && mode <= 0o777 && (1...1023).contains(size)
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

    private static func crc(_ data: Span<UInt8>) -> UInt64 {
        var n = UInt32.max
        for i in 0..<data.count { n = (n >> 8) ^ table[Int((n ^ UInt32(data[i])) & 255)] }
        return UInt64(~n)
    }

    private static func header(_ start: UInt64) -> (generation: UInt64, checksum: UInt64) {
        var header = Sector(repeating: 0)
        var buffer = header.mutableSpan
        guard VirtioBlock.read(start, into: &buffer),
              header.span.extracting(0..<8).equals(magic),
              crc(header.span.extracting(0..<24)) == header.span.littleWord(at: 24)
        else { return (0, 0) }
        return (header.span.littleWord(at: 8), header.span.littleWord(at: 16))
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
            if candidate.generation > 0, Self.load(start, candidate.checksum, &files, &bytes) {
                bank = start
                generation = candidate.generation
                return true
            }
        }
        for i in Self.slots { files[i] = TemporaryFile() }
        return false
    }

    #if PACKAGES && XFCE
    // Negative parent IDs below the six reserved roots refer to read-only
    // directory entries under /usr/local. Store canonical paths instead
    // of image indices so an image rebuild cannot silently redirect writes.
    static func same(_ a: Span<UInt8>, _ b: Span<UInt8>) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count where a[i] != b[i] { return false }
        return true
    }

    static func localParent(_ index: Int) -> Int? {
        let allowed = BaseImage.path(index) { path in
            path.count >= 10 && path.count <= 128 &&
            path.extracting(0..<10).equals("/usr/local") && (path.count == 10 || path[10] == 47)
        }
        return allowed == true ? -7 - index : nil
    }

    private static func restoreParent(_ path: Span<UInt8>, child: Span<UInt8>) -> Int? {
        var parent = BaseImage.root, start = 1
        while start < path.count {
            var end = start
            while end < path.count && path[end] != 47 { end += 1 }
            guard let next = BaseImage.lookup(parent, path.extracting(start..<end)),
                  let info = BaseImage.stat(next), info.mode & 0o170000 == 0o040000 else { return nil }
            parent = next
            start = end + 1
        }
        guard let ref = localParent(parent), BaseImage.lookup(parent, child) == nil,
              BaseImage.path(parent, { same($0, path) }) == true else { return nil }
        return ref
    }
    #endif

    private static func load(_ start: UInt64, _ checksum: UInt64, _ files: inout Files,
                             _ bytes: inout Payload) -> Bool {
        var directory = Directory(repeating: 0)
        var pos = 0
        while pos < directory.count {
            let n = min(65536, directory.count - pos)
            var part = directory.mutableSpan._consumingExtracting(pos..<(pos + n))
            guard VirtioBlock.read(start + 1 + UInt64(pos / 512), into: &part) else { return false }
            pos += n
        }
        guard crc(directory.span) == checksum else { return false }
        var block = Block(repeating: 0)
        for i in slots {
            let offset = (i - slots.lowerBound) * 512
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
            // Byte 5 was reserved (zero) in the original v3 records.
            // Reject out-of-bounds and duplicate claims before reading.
            let extent = Int(record[5])
            if extent != 0 {
                guard extent <= extents.count else { return false }
                for j in slots.lowerBound..<i where files[j].extent == extent { return false }
                files[i].extent = extent
            }
            #endif
            let backing = files[i].backing(i)
            guard valid(kind: record[2], mode: mode, size: size, backing: backing),
                  uid < UInt32.max, gid < UInt32.max,
                  length != 1 || name.bytes[0] != 46,
                  length != 2 || name.bytes[0] != 46 || name.bytes[1] != 46 else { return false }
            for n in 0..<length where name.bytes[n] == 0 || name.bytes[n] == 47 { return false }
            let parentIndex: Int
            #if PACKAGES && XFCE
            let pathLength = Int(record[3])
            if pathLength > 0 {
                guard parent == 0, pathLength <= 128,
                      let ref = restoreParent(record.extracting(384..<(384 + pathLength)),
                                              child: record.extracting(64..<(64 + length))) else { return false }
                parentIndex = ref
            } else {
                guard parent == 0 || slots.contains(parent) else { return false }
                parentIndex = parent == 0 ? -4 : parent
            }
            #else
            guard parent == 0 || slots.contains(parent) else { return false }
            parentIndex = parent == 0 ? -4 : parent
            #endif
            for j in slots.lowerBound..<i where files[j].parent == parentIndex && files[j].name.count == length {
                var equal = true
                for k in 0..<length where files[j].name.bytes[k] != name.bytes[k] { equal = false; break }
                if equal { return false }
            }
            files[i].name = name
            files[i].parent = parentIndex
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
                var cursor = 0
                while cursor < Int(size) {
                    let n = min(block.count, Int(size) - cursor)
                    let rounded = (n + 511) & ~511
                    var chunk = block.mutableSpan._consumingExtracting(0..<rounded)
                    guard VirtioBlock.read(sector(start, backing) + UInt64(cursor / 512), into: &chunk) else { return false }
                    for j in 0..<n { bytes[base + cursor + j] = chunk[j] }
                    cursor += n
                }
                let checked = contents(bytes, backing, Int(size)) { data in
                    crc(data) == record.littleWord(at: 40) && (record[2] != 2 || validLink(data))
                }
                guard checked else { return false }
            }
        }
        // Reject orphans and loops before exposing any entry to path lookup.
        for i in slots where files[i].name.count > 0 {
            var parent = files[i].parent
            var remaining = slots.count
            while parent != -4 {
                #if PACKAGES && XFCE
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
        let start: UInt64 = bank == 1 ? Self.secondBank : 1
        var header = Sector(repeating: 0)
        // Invalidate the older bank first. The active bank is never modified.
        guard VirtioBlock.write(start, from: header.span), VirtioBlock.flush() else { return false }
        var directory = Directory(repeating: 0)
        var block = Block(repeating: 0)
        for i in Self.slots where files[i].name.count > 0 {
            let item = files[i]
            let backing = item.backing(i)
            let kind: UInt8 = item.isDirectory ? 1 : item.isSymlink ? 2 : 0
            guard item.attributes.uid < UInt32.max, item.attributes.gid < UInt32.max,
                  (1...255).contains(item.name.count), !(item.isDirectory && item.isSymlink),
                  item.size >= 0, Self.valid(kind: kind, mode: item.attributes.mode, size: UInt64(item.size), backing: backing)
            else { return false }
            let offset = (i - Self.slots.lowerBound) * 512
            directory[offset] = UInt8(item.name.count)
            #if PACKAGES && XFCE
            directory[offset + 5] = UInt8(item.extent)
            if item.parent <= -7 {
                let dir = -7 - item.parent
                guard Self.localParent(dir) == item.parent,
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
        }
        var pos = 0
        while pos < directory.count {
            let next = min(pos + 65536, directory.count)
            guard VirtioBlock.write(start + 1 + UInt64(pos / 512),
                                    from: directory.span.extracting(pos..<next)) else { return false }
            pos = next
        }
        guard VirtioBlock.flush() else { return false }
        let magic = Self.magic.utf8Span.span
        for i in 0..<8 { header[i] = magic[i] }
        var fields = header.mutableSpan
        fields.storeWord(generation + 1, at: 8)
        fields.storeWord(Self.crc(directory.span), at: 16)
        fields.storeWord(Self.crc(fields.span.extracting(0..<24)), at: 24)
        guard VirtioBlock.write(start, from: header.span), VirtioBlock.flush() else { return false }
        #if PACKAGES
        // Only a flushed bank can be reused. The other bank stays intact
        // even when the final header write fails.
        let flushed: UInt8 = start == 1 ? 1 : 2
        for i in Self.slots {
            let n = i - Self.slots.lowerBound
            let size = files[i].size
            if files[i].name.count == 0 || size == 0 { copies[n].banks = 0 }
            else { copies[n].banks |= flushed }
        }
        #endif
        generation += 1
        bank = start
        dirty = false
        return true
    }
}
#endif
