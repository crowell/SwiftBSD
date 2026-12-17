#if STORAGE
// Two complete snapshots occupy disjoint halves of a dedicated 16 MiB
// drive. Sector zero is immutable. No offsets or lengths supplied by the
// disk are used to address either DMA buffers or the block device.
struct DataVolume {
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
    private typealias Sector = InlineArray<512, UInt8>
    private typealias Directory = InlineArray<49152, UInt8>
    private typealias Block = InlineArray<65536, UInt8>
    static let slots = 32..<128
    private var bank: UInt64 = 0
    private var generation: UInt64 = 0
    var mounted: Bool { generation != 0 }
    var dirty = false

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
              header.span.extracting(0..<8).equals("SBSDBNK1"),
              crc(header.span.extracting(0..<24)) == header.span.littleWord(at: 24)
        else { return (0, 0) }
        return (header.span.littleWord(at: 8), header.span.littleWord(at: 16))
    }

    mutating func mount(_ files: inout Files, _ bytes: inout Payload) -> Bool {
        var identity = Sector(repeating: 0)
        var buffer = identity.mutableSpan
        guard !mounted, VirtioBlock.start(), VirtioBlock.sectors == 32768,
              VirtioBlock.read(0, into: &buffer),
              identity.span.extracting(0..<16).equals("SwiftBSD Data v1"),
              identity.span.littleWord(at: 16) == VirtioBlock.sectors else { return false }
        for i in 24..<512 where identity[i] != 0 { return false }
        let first = Self.header(1)
        let second = Self.header(16385)
        for attempt in 0..<2 {
            let newerFirst = first.generation >= second.generation
            let left = (attempt == 0) == newerFirst
            let candidate = left ? first : second
            let start: UInt64 = left ? 1 : 16385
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

    private static func load(_ start: UInt64, _ checksum: UInt64, _ files: inout Files,
                             _ bytes: inout Payload) -> Bool {
        var directory = Directory(repeating: 0)
        var buffer = directory.mutableSpan
        guard VirtioBlock.read(start + 1, into: &buffer), crc(directory.span) == checksum else { return false }
        var block = Block(repeating: 0)
        for i in slots {
            let offset = (i - slots.lowerBound) * 512
            let record = directory.span.extracting(offset..<(offset + 512))
            let length = Int(record[0])
            if length == 0 { continue }
            let parent = Int(record[1])
            let mode = record.littleWord(at: 8)
            let uid = record.littleWord(at: 16)
            let gid = record.littleWord(at: 24)
            let size = record.littleWord(at: 32)
            let name = TemporaryFile.Name(record.extracting(64..<(64 + length)))
            guard record[2] <= 1, parent == 0 || slots.contains(parent),
                  uid < UInt32.max, gid < UInt32.max, size <= 65536,
                  record[2] == 1 ? (mode <= 0o1777 && size == 0) : mode <= 0o777,
                  length != 1 || name.bytes[0] != 46,
                  length != 2 || name.bytes[0] != 46 || name.bytes[1] != 46 else { return false }
            for n in 0..<length where name.bytes[n] == 0 || name.bytes[n] == 47 { return false }
            let parentIndex = parent == 0 ? -4 : parent
            for j in slots.lowerBound..<i where files[j].parent == parentIndex && files[j].name.count == length {
                var equal = true
                for k in 0..<length where files[j].name.bytes[k] != name.bytes[k] { equal = false; break }
                if equal { return false }
            }
            files[i].name = name
            files[i].parent = parentIndex
            files[i].isDirectory = record[2] != 0
            files[i].attributes = FilePermissions(uid: uid, gid: gid, mode: mode)
            files[i].size = Int(size)
            if size > 0 {
                var chunk = block.mutableSpan
                guard VirtioBlock.read(start + 97 + UInt64(i - slots.lowerBound) * 128, into: &chunk),
                      crc(block.span.extracting(0..<Int(size))) == record.littleWord(at: 40) else { return false }
                for j in 0..<Int(size) { bytes[i * 65536 + j] = block[j] }
            }
        }
        // Reject orphans and loops before exposing any entry to path lookup.
        for i in slots where files[i].name.count > 0 {
            var parent = files[i].parent
            var remaining = slots.count
            while parent != -4 {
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
        let start: UInt64 = bank == 1 ? 16385 : 1
        var header = Sector(repeating: 0)
        // Invalidate the older bank first. The active bank is never modified.
        guard VirtioBlock.write(start, from: header.span), VirtioBlock.flush() else { return false }
        var directory = Directory(repeating: 0)
        var block = Block(repeating: 0)
        for i in Self.slots where files[i].name.count > 0 {
            let item = files[i]
            guard item.attributes.uid < UInt32.max, item.attributes.gid < UInt32.max,
                  item.parent == -4 || Self.slots.contains(item.parent),
                  (1...255).contains(item.name.count), (0...65536).contains(item.size) else { return false }
            let offset = (i - Self.slots.lowerBound) * 512
            directory[offset] = UInt8(item.name.count)
            directory[offset + 1] = item.parent == -4 ? 0 : UInt8(item.parent)
            directory[offset + 2] = item.isDirectory ? 1 : 0
            for j in 0..<item.name.count { directory[offset + 64 + j] = item.name.bytes[j] }
            let data = bytes.span.extracting((i * 65536)..<(i * 65536 + item.size))
            var record = directory.mutableSpan
            record.storeWord(item.attributes.mode, at: offset + 8)
            record.storeWord(item.attributes.uid, at: offset + 16)
            record.storeWord(item.attributes.gid, at: offset + 24)
            record.storeWord(UInt64(item.size), at: offset + 32)
            record.storeWord(Self.crc(data), at: offset + 40)
            if item.size > 0 {
                let rounded = (item.size + 511) & ~511
                for j in 0..<item.size { block[j] = data[j] }
                for j in item.size..<rounded { block[j] = 0 }
                guard VirtioBlock.write(start + 97 + UInt64(i - Self.slots.lowerBound) * 128,
                                        from: block.span.extracting(0..<rounded)) else { return false }
            }
        }
        guard VirtioBlock.write(start + 1, from: directory.span), VirtioBlock.flush() else { return false }
        let magic = "SBSDBNK1".utf8Span.span
        for i in 0..<8 { header[i] = magic[i] }
        var fields = header.mutableSpan
        fields.storeWord(generation + 1, at: 8)
        fields.storeWord(Self.crc(directory.span), at: 16)
        fields.storeWord(Self.crc(fields.span.extracting(0..<24)), at: 24)
        guard VirtioBlock.write(start, from: header.span), VirtioBlock.flush() else { return false }
        generation += 1
        bank = start
        dirty = false
        return true
    }
}
#endif
