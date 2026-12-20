import Foundation

private final class Disk: UFSWritableDevice {
    var grouped = false
    var group = UFSCommitGroup()
    var ticks: UInt64 = 0
    func primary(_ sector: UInt64, _ bytes: Span<UInt8>, dirty: Bool) -> Bool {
        if grouped && (dirty ? group.reuse(now: ticks) : group.stage(bytes, now: ticks, interval: 10)) {
            return true
        }
        return write(sector, from: bytes) && flush()
    }
    func checkpoint(_ interval: UInt64 = 0) -> Bool {
        group.checkpoint(now: ticks, interval: interval) { write(128, from: $0) && flush() }
    }
    var writes = 0
    var maxWriteBytes = 65536
    var largestWrite = 0
    var failFlush = false
    var flushes = 0
    var failWriteAt: Int?
    var failFlushAt: Int?
    func flush() -> Bool {
        flushes += 1
        if let failFlushAt, flushes == failFlushAt { return false }
        return !failFlush
    }
    func write(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        precondition(bytes.count >= 512 && bytes.count <= maxWriteBytes && bytes.count % 512 == 0)
        precondition(sector < sectors && UInt64(bytes.count / 512) <= sectors - sector)
        largestWrite = max(largestWrite, bytes.count)
        writes += 1
        if let failWriteAt, writes == failWriteAt { return false }
        let start = Int(sector) * 512
        for i in 0..<bytes.count { data[start + i] = bytes[i] }
        return true
    }

    var data: Data
    var failure: UInt64?
    var reads = 0
    init(_ bytes: Data) { data = bytes }
    var sectors: UInt64 { UInt64(data.count / 512) }
    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        precondition(bytes.count >= 512 && bytes.count <= 65536 && bytes.count % 512 == 0)
        precondition(sector < sectors && UInt64(bytes.count / 512) <= sectors - sector)
        if grouped && sector == 128 && bytes.count == 8192 && group.read(into: &bytes) { return true }
        reads += 1
        if let failure, failure >= sector && failure - sector < UInt64(bytes.count / 512) { return false }
        let start = Int(sector) * 512
        for i in 0..<bytes.count { bytes[i] = data[start + i] }
        return true
    }
}

private extension Data {
    mutating func put(_ value: Int, at i: Int, bytes: Int = 4) {
        for j in 0..<bytes { self[i + j] = UInt8(truncatingIfNeeded: value >> (8 * j)) }
    }

    mutating func put(_ value: String, at i: Int) {
        replaceSubrange(i..<(i + value.utf8.count), with: value.utf8)
    }
}

@main
struct UFS2Tests {
    private static let sb = 65536
    private static let root = 169 * 512
    private static let directory = 185 * 512
    private static let file = (1024 + 168) * 512 + 256
    private static let doubleBlock = 12 + 512
    private static let tripleBlock = doubleBlock + 512 * 512

    // Two cylinder groups, 4096-byte blocks, 512-byte fragments. The
    // regular file starts in group 1 but its first data blocks are in
    // group 0, in reverse order. Most of this 1 GiB file is sparse.
    private static func fixture() -> Data {
        var data = Data(count: 2048 * 512)
        let fields = [8: 144, 12: 160, 16: 168, 20: 184, 44: 2, 48: 4096,
                      52: 512, 56: 8, 104: 1536, 116: 512, 120: 16, 156: 512,
                      184: 32, 188: 1024, 1000: 65536, 1080: 2048, 1096: 184,
                      1320: 120, 1372: 0x19540119]
        for (offset, value) in fields { data.put(value, at: sb + offset) }
        func inode(_ i: Int, _ type: Int, _ size: Int, _ pointer: Int) {
            data.put(type | 0o644, at: i, bytes: 2)
            data.put(1, at: i + 2, bytes: 2)
            data.put(size, at: i + 16, bytes: 8)
            data.put(pointer, at: i + 112, bytes: 8)
        }
        inode(root, 0o040000, 512, 185)
        var pos = 0
        for (number, name, type) in [(2, ".", 4), (2, "..", 4), (33, "data", 8),
                                    (34, "tail", 8), (35, "link", 10), (36, "dir", 10),
                                    (37, "loop", 10), (38, "long", 10)] {
            let offset = directory + pos
            let length = number == 38 ? 512 - pos : 16
            data.put(number, at: offset)
            data.put(length, at: offset + 4, bytes: 2)
            data[offset + 6] = UInt8(type)
            data[offset + 7] = UInt8(name.utf8.count)
            data.put(name, at: offset + 8)
            pos += length
        }
        inode(file, 0o100000, (tripleBlock + 2) * 4096, 200)
        data.put(4_500_000_000, at: file + 32, bytes: 8)
        data.put(1_600_000_000, at: file + 40, bytes: 8)
        data.put(123_456_789, at: file + 64)
        data.put(987_654_321, at: file + 68)
        data.put(192, at: file + 120)
        data.put(208, at: file + 200)
        data.put(216, at: file + 208)
        data.put(224, at: file + 216)
        data.put(232, at: file + 224)
        data.put(240, at: 216 * 512)
        data.put(248, at: 216 * 512 + 8)
        data.put(256, at: 216 * 512 + 511 * 8)
        data.put(264, at: 224 * 512)
        data.put(272, at: 264 * 512)
        data.put(280, at: 232 * 512)
        data.put(288, at: 280 * 512)
        data.put(296, at: 288 * 512 + 8)
        for (index, sector) in [200, 192, 208, 240, 248, 256, 272, 296].enumerated() {
            let start = sector * 512
            data.replaceSubrange(start..<(start + 4096), with: repeatElement(UInt8(index + 1), count: 4096))
        }
        inode(file + 256, 0o100000, 6, 190)
        data.put("hello\n", at: 190 * 512)
        for (index, name) in ["tail", "/", "loop"].enumerated() {
            let i = file + (index + 2) * 256
            inode(i, 0o120000, name.utf8.count, 0)
            data.put(name, at: i + 112)
        }
        inode(file + 5 * 256, 0o120000, 120, 191)
        data.put(String(repeating: "/", count: 116) + "tail", at: 191 * 512)
        return data
    }

    private static func read(_ fs: UFS2<Disk>, _ file: UFSInode, _ offset: Int, _ count: Int) -> [UInt8]? {
        var result = [UInt8](repeating: 0xff, count: count)
        var out = result.mutableSpan
        guard let n = fs.read(file, offset: UInt64(offset), into: &out) else { return nil }
        result.removeLast(count - n)
        return result
    }

    private static func reads(_ image: Data) {
        let disk = Disk(image)
        let fs = UFS2.mount(disk)!
        let file = fs.lookup("/data".utf8Span.span)!
        precondition(file.regular && file.inode == 33 && fs.stat(64) == nil)
        precondition(file.atime == 4_500_000_000 && file.atimeNanos == 987_654_321)
        precondition(file.mtime == 1_600_000_000 && file.mtimeNanos == 123_456_789)
        precondition(!fs.setTimes(file, access: nil, modified: (10, 20), now: (30, 40)) && disk.writes == 0)
        precondition(fs.stat(.max) == nil && fs.stat(1) == nil)
        precondition(read(fs, file, 4094, 5) == [1, 1, 2, 2, 2])
        precondition(read(fs, file, 8191, 4) == [2, 0, 0, 0])
        precondition(read(fs, file, 12 * 4096 - 2, 4) == [3, 3, 4, 4])
        let before = disk.reads
        precondition(read(fs, file, 12 * 4096, 8192)?.last == 5)
        precondition(disk.reads - before == 3) // two blocks and one indirect sector
        precondition(read(fs, file, doubleBlock * 4096 - 1, 2) == [6, 7])
        precondition(read(fs, file, tripleBlock * 4096 - 1, 2) == [0, 0])
        precondition(read(fs, file, Int(file.size) - 3, 9) == [8, 8, 8])
        precondition(read(fs, file, Int.max, 32) == [])
        disk.failure = 216
        precondition(read(fs, file, 12 * 4096, 1) == nil)
        disk.failure = 192
        precondition(read(fs, file, 4095, 3) == nil)
        disk.failure = nil
        let root = fs.stat(2)!
        precondition(read(fs, root, 0, 20) == nil)
        var names = [String]()
        precondition(fs.visit(root) { name, _ in
            names.append(String(decoding: (0..<name.count).map { name[$0] }, as: UTF8.self))
            return true
        })
        precondition(names == [".", "..", "data", "tail", "link", "dir", "loop", "long"])
        for path in ["/tail", "//./tail", "/link", "/dir/tail", "/long"] {
            let tail = fs.lookup(path.utf8Span.span)!
            precondition(tail.inode == 34 && read(fs, tail, 1, 8) == Array("ello\n".utf8))
        }
        var boot = UFS2.BootReader(fs)
        var payload = [UInt8](repeating: 0, count: 6)
        func load(_ path: String) -> Bool {
            var target = payload.mutableSpan
            return boot.readExact(path.utf8Span.span, into: &target)
        }
        precondition(load("/tail") && payload == Array("hello\n".utf8))
        let cached = disk.reads
        precondition(load("/tail") && disk.reads == cached + 2) // inode and data only
        for path in ["/link", "/long", "/dir/tail", "/tail", "//./tail"] {
            precondition(load(path) && payload == Array("hello\n".utf8))
        }
        for path in ["", "/", "tail", "/tail/", "/data", "/absent", "/loop", "/tail/child"] {
            precondition(!load(path))
        }
        disk.failure = 185
        precondition(!load("/dir/tail"))
        disk.failure = nil
        precondition(load("/tail"))
        let link = fs.lookup("/link".utf8Span.span, follow: false)!
        precondition(link.symlink && read(fs, link, 2, 4) == Array("il".utf8))
        for path in ["", "tail", "/missing", "/tail/", "/loop", "/tail/x",
                     "/" + String(repeating: "x", count: 1023)] {
            precondition(fs.lookup(path.utf8Span.span) == nil)
        }
    }

    private static func malformed(_ image: Data) {
        let disk = Disk(image)
        precondition(UFS2(disk, start: .max) == nil && UFS2(disk, sectors: .max) == nil)
        precondition(UFS2(disk, sectors: disk.sectors - 1) == nil)
        for field in [8, 12, 16, 20, 44, 48, 52, 56, 100, 104, 116, 120, 156, 184, 188,
                      1000, 1080, 1096, 1320, 1372] {
            disk.data = image
            disk.data.put(-1, at: sb + field)
            precondition(UFS2(disk) == nil)
        }
        disk.data = image
        disk.data.put(0x200, at: sb + 1312)
        disk.data.put(1, at: sb + 1308)
        precondition(UFS2(disk) == nil) // incorrect superblock check-hash
        disk.data.put(4, at: sb + 1308)
        precondition(UFS2(disk) == nil) // incorrect inode check-hash
        for (pos, value) in [(0, 64), (4, 0), (4, 513), (4, 510), (7, 16), (8, 47), (9, 9)] {
            disk.data = image
            disk.data.put(value, at: directory + pos, bytes: pos == 4 ? 2 : 1)
            let fs = UFS2(disk)!
            precondition(!fs.visit(fs.stat(2)!) { _, _ in true })
        }
        for pointer in [-1, 128, 168, 184, 201, 1024 + 144, 2048] {
            disk.data = image
            disk.data.put(pointer, at: file + 112, bytes: 8)
            let fs = UFS2(disk)!
            precondition(read(fs, fs.stat(33)!, 0, 1) == nil)
        }
        for i in [file + 216, 224 * 512, 264 * 512] {
            disk.data = image
            disk.data.put(-1, at: i, bytes: 8)
            let fs = UFS2(disk)!
            precondition(read(fs, fs.stat(33)!, doubleBlock * 4096, 1) == nil)
        }
    }

    private static func partitions(_ image: Data) {
        // The amd64 memstick's FreeBSD slice contains a BSD disklabel.
        var mbr = Data(count: 17 * 512)
        mbr.put(0xaa55, at: 510, bytes: 2)
        mbr[450] = 0xa5
        mbr.put(1, at: 454)
        mbr.put(2064, at: 458)
        let fields = [0: 0x82564557, 40: 512, 132: 0x82564557, 138: 8,
                      148: 2048, 152: 16, 160: 7, 180: 2064]
        for (offset, value) in fields { mbr.put(value, at: 1024 + offset) }
        var checksum = 0
        for i in 0..<138 {
            checksum ^= Int(mbr[1024 + 2 * i]) | Int(mbr[1025 + 2 * i]) << 8
        }
        mbr.put(checksum, at: 1024 + 136, bytes: 2)
        mbr.append(image)
        precondition(UFS2.mount(Disk(mbr))?.start == 17)
        mbr[1024 + 136] ^= 1
        precondition(UFS2.mount(Disk(mbr)) == nil)
        mbr.put(2065, at: 458)
        precondition(UFS2.mount(Disk(mbr)) == nil)

        // Standard GPT with a single freebsd-ufs entry. Both CRCs were
        // computed independently with zlib.crc32 on the serialized bytes.
        var gpt = Data(count: 34 * 512)
        gpt.put(0xaa55, at: 510, bytes: 2)
        gpt[450] = 0xee
        gpt.put(1, at: 454)
        gpt.put(2114, at: 458)
        gpt.put("EFI PART", at: 512)
        let header = [8: 65536, 12: 92, 16: 0x14609765, 24: 1, 32: 2114, 40: 34,
                      48: 2081, 56: 1, 72: 2, 80: 128, 84: 128, 88: 0x322d6a9f]
        for (offset, value) in header { gpt.put(value, at: 512 + offset) }
        gpt.put(0x11d66ecf516e7cb6, at: 1024, bytes: 8)
        gpt.put(0x2b71092d0200f88f, at: 1032, bytes: 8)
        gpt.put(2, at: 1040)
        gpt.put(34, at: 1056)
        gpt.put(2081, at: 1064)
        gpt.append(image)
        gpt.append(Data(count: 33 * 512))
        precondition(UFS2.mount(Disk(gpt))?.start == 34)
        gpt[1024 + 127] ^= 1
        precondition(UFS2.mount(Disk(gpt)) == nil)
        gpt[1024 + 127] ^= 1
        gpt[512 + 16] ^= 1
        precondition(UFS2.mount(Disk(gpt)) == nil)
    }

    // Optional arguments are real FreeBSD memsticks or installed images.
    private static func release(_ path: String) throws {
        let image = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        let disk = Disk(image)
        guard let fs = UFS2.mount(disk) else { fatalError("No UFS2 volume in \(path)") }
        let shell = fs.lookup("/bin/sh".utf8Span.span)!
        let elf = read(fs, shell, 0, 20)!
        precondition(elf.starts(with: [127, 69, 76, 70]) && (elf[18] == 62 || elf[18] == 183))
        let fstab = fs.lookup("/etc/fstab".utf8Span.span)!
        let text = String(decoding: read(fs, fstab, 0, 1024)!, as: UTF8.self)
        precondition(text.contains("ufs"))
        let installer = fs.lookup("/usr/sbin/bsdinstall".utf8Span.span)!
        precondition(read(fs, installer, 0, 9) == Array("#!/bin/sh".utf8))
        let libc = fs.lookup("/lib/libc.so.7".utf8Span.span)!
        precondition(libc.size > 12 * fs.blockSize && libc.size < 16 << 20)
        let library = read(fs, libc, 0, Int(libc.size))!
        precondition(library.starts(with: [127, 69, 76, 70]))
        let offset = Int(12 * fs.blockSize) - 137
        precondition(read(fs, libc, offset, 1000) == Array(library[offset..<(offset + 1000)]))
        if text.contains("FreeBSD_Install") {
            precondition(text == "/dev/ufs/FreeBSD_Install / ufs ro,noatime 1 1\n")
        } else if let rescue = fs.lookup("/rescue/rescue".utf8Span.span) {
            let local = elf[18] == 62 ? ".build/x86_64/rescue" : ".build/rescue"
            if FileManager.default.fileExists(atPath: local) {
                let expected = try Data(contentsOf: URL(fileURLWithPath: local))
                precondition(rescue.size == expected.count)
                precondition(Data(read(fs, rescue, 0, expected.count)!) == expected)
            }
        }
        print("UFS2 \(path) at LBA \(fs.start), ELF machine \(elf[18]), libc \(libc.size) bytes")
    }

    // Tests/ufs.py creates these fixtures with the release's newfs and cp.
    private static func newfs(_ path: String, size: UInt64) throws {
        let image = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        let disk = Disk(image)
        let fs = UFS2(disk)!
        precondition(fs.blockSize == size && fs.fragmentSize == size / 8)
        let data = fs.lookup("/dir/data".utf8Span.span)!
        precondition(data.regular && data.size == 251 * 10001 && data.links == 2)
        for name in ["/hard", "/link", "/abs/data"] {
            precondition(fs.lookup(name.utf8Span.span)?.inode == data.inode)
        }
        let sample = read(fs, data, 0, Int(data.size))!
        for i in sample.indices { precondition(sample[i] == UInt8(i % 251)) }
        let sparse = fs.lookup("/sparse".utf8Span.span)!
        precondition(sparse.size == (4 << 20) + 4096)
        let tail = read(fs, sparse, (4 << 20) - 513, 4609)!
        precondition(tail.prefix(513).allSatisfy { $0 == 0 })
        precondition(tail.dropFirst(513).elementsEqual(sample.prefix(4096)))
        // A modified primary superblock must fail metadata verification.
        disk.data[sb + 144] ^= 1
        precondition(UFS2(disk) == nil)
        print("FreeBSD newfs UFS2, block size \(size), hard links, symlinks and sparse read passed")
    }

    // Fill a newfs fixture to the last fragment. Whole blocks include
    // the file's own indirect tables. Keep the names short so creating
    // them does not itself grow the directory and use another fragment.
    private static func pressure(_ fs: UFS2<Disk>, _ disk: Disk, _ home: UFSInode, now: UInt64) {
        func field(_ offset: Int, _ width: Int = 4, at base: Int = sb) -> Int {
            (0..<width).reduce(0) { $0 | Int(disk.data[base + offset + $1]) << (8 * $1) }
        }
        func create(_ name: String) -> UFSInode {
            fs.create(home, name.utf8Span.span, mode: 0o644, uid: 0, gid: 0, now: now)!
        }
        let initial = fs.usage()!
        let b = Int(fs.blockSize), n = b / 8, f = Int(fs.fragmentSize)
        let ipg = field(184), fpg = field(188)
        let cg = Int(home.inode) / ipg
        let group = (cg * fpg + field(12)) * f
        let blocks = field(1016, 8), fragments = field(1032, 8)
        let fill = create("f")
        let files = (0..<fragments).map { create("x\($0)") }
        // One single table, then a double root and a table per n blocks.
        let tables = blocks <= 13 + n ? 1 : 2 + (blocks - 14) / (n + 1)
        let bytes = [UInt8](repeating: 77, count: (blocks - tables) * b)
        precondition(fs.replace(fill, from: bytes.span, now: now))
        precondition(field(1016, 8) == 0 && fs.usage()!.free == UInt64(fragments))
        let local = field(36, at: group)
        precondition(local + 2 <= fragments)
        func consume(_ i: Int) {
            precondition(fs.write(files[i], offset: 0, from: "x".utf8Span.span, now: now) == 1)
        }
        for i in 0..<local { consume(i) }
        precondition(field(36, at: group) == 0)
        // Inodes in the full group, directory and long symlink contents
        // in another. Leave both on the final image for FreeBSD to check.
        let folder = fs.mkdir(home, "m".utf8Span.span, mode: 0o755, uid: 0, gid: 0, now: now)!
        let path = String(repeating: "/", count: 200) + "dir/m"
        let link = fs.symlink(home, "l".utf8Span.span, target: path.utf8Span.span, uid: 0, gid: 0, now: now)!
        for file in [folder, link] {
            let index = Int(file.inode)
            precondition(index / ipg == cg)
            let inode = (cg * fpg + field(16)) * f + index % ipg * 256
            precondition(field(112, 8, at: inode) / fpg != cg)
        }
        for i in local..<(fragments - 2) { consume(i) }
        precondition(fs.usage()?.free == 0)
        let writes = disk.writes
        precondition(fs.write(files.last!, offset: 0, from: "x".utf8Span.span, now: now) == nil)
        precondition(fs.mkdir(home, "n".utf8Span.span, mode: 0o755, uid: 0, gid: 0, now: now) == nil)
        precondition(fs.symlink(home, "o".utf8Span.span, target: path.utf8Span.span, uid: 0, gid: 0, now: now) == nil)
        precondition(fs.writable() && disk.writes == writes)
        precondition(fs.remove(home, "f".utf8Span.span, now: now))
        for i in files.indices { precondition(fs.remove(home, "x\(i)".utf8Span.span, now: now)) }
        let final = fs.usage()!
        precondition(final.free + 2 == initial.free && final.available + 2 == initial.available)
    }

    private static func indirect(_ fs: UFS2<Disk>, _ disk: Disk, now: UInt64) {
        // Start with a full map and data blocks written by FreeBSD.
        let file = fs.lookup("/dir/indirect".utf8Span.span)!
        let b = fs.blockSize, boundary = 12 * b, f = Int(fs.fragmentSize)
        precondition(file.size == 14 * b && file.blocks == 15 * b / 512)
        func value(_ offset: Int, width: Int = 4) -> Int {
            (0..<width).reduce(0) { $0 | Int(disk.data[offset + $1]) << (8 * $1) }
        }
        let ipg = value(sb + 184), fpg = value(sb + 188)
        let base = (Int(file.inode) / ipg * fpg + value(sb + 16)) * f
        let inode = base + Int(file.inode) % ipg * 256
        let root = value(inode + 208, width: 8)
        let table = root * f
        // Absent, overlapping, metadata and unaccounted indirect pointers
        // must fail before marking the volume dirty or freeing any blocks.
        let writes = disk.writes, second = value(table + 8, width: 8)
        for bad in [0, 1, root, value(inode + 112, width: 8), value(table, width: 8)] {
            disk.data.put(bad, at: table + 8, bytes: 8)
            precondition(!fs.truncate(file, size: 0, now: now))
        }
        disk.data.put(second, at: table + 8, bytes: 8)
        disk.data.put(second, at: table + Int(b) - 8, bytes: 8)
        precondition(!fs.truncate(file, size: 0, now: now))
        disk.data.put(0, at: table + Int(b) - 8, bytes: 8)
        disk.failure = UInt64(table / 512)
        precondition(!fs.truncate(file, size: 0, now: now))
        disk.failure = nil
        precondition(disk.writes == writes)
        let before = fs.usage()!
        precondition(fs.truncate(file, size: boundary - 1, now: now))
        let direct = fs.stat(file.inode)!
        precondition(direct.blocks == boundary / 512)
        let last = Int(boundary) - 2
        precondition(read(fs, direct, last, 2) == [UInt8(last % 251)])
        precondition(fs.truncate(file, size: 0, now: now))
        let empty = fs.usage()!
        precondition(empty.free == before.free + 15 * (b / fs.fragmentSize))
        let limit = (12 + b / 8) * b
        let start = disk.writes
        precondition(!fs.truncate(file, size: .max, now: now))
        precondition(start == disk.writes && fs.writable())
        let triple = limit + b * (b / 8) * (b / 8)
        for (base, blocks) in [(limit, 3), (triple, 4)] {
            precondition(fs.truncate(file, size: base + 1, now: now))
            precondition(fs.write(file, offset: base, from: "X".utf8Span.span, now: now) == 1)
            let large = fs.stat(file.inode)!
            precondition(large.blocks == UInt64(blocks) * b / 512)
            precondition(read(fs, large, Int(base - 1), 2) == [0, 88])
            precondition(fs.truncate(file, size: 0, now: now) && fs.usage()?.free == empty.free)
        }
        // Cross the direct boundary, then a sector in the indirect map.
        precondition(fs.write(file, offset: boundary - 1, from: "bridge".utf8Span.span, now: now) == 6)
        precondition(fs.stat(file.inode)?.blocks == 3 * b / 512)
        precondition(fs.write(file, offset: boundary + 20, from: "near".utf8Span.span, now: now) == 4)
        precondition(fs.write(file, offset: 78 * b + 2, from: "far".utf8Span.span, now: now) == 3)
        let grown = fs.stat(file.inode)!
        precondition(grown.blocks == 4 * b / 512 && grown.size == 78 * b + 5)
        precondition(read(fs, grown, Int(78 * b), 8) == [0, 0, 102, 97, 114])
        precondition(read(fs, grown, Int(boundary + 20), 4) == Array("near".utf8))
        if b == 4096 {
            // Last slot of the single-indirect block. The other geometries
            // have a single-indirect range larger than these 64 MiB disks.
            precondition(fs.write(file, offset: limit - 1, from: "X".utf8Span.span, now: now) == 1)
            let full = fs.stat(file.inode)!
            precondition(full.size == limit && full.blocks == 5 * b / 512)
            precondition(read(fs, full, Int(limit - 2), 4) == [0, 88])
        }
        precondition(fs.truncate(file, size: boundary + 5, now: now))
        precondition(fs.truncate(file, size: boundary + 25, now: now))
        let shrunk = fs.stat(file.inode)!
        precondition(shrunk.blocks == 3 * b / 512)
        let tail = read(fs, shrunk, Int(boundary - 1), 26)!
        precondition(tail.prefix(6).elementsEqual("bridge".utf8))
        precondition(tail.dropFirst(6).allSatisfy { $0 == 0 })
        precondition(fs.truncate(file, size: 0, now: now) && fs.usage()?.free == empty.free)
        // Leave a single-indirect file for the subsequent FreeBSD mount.
        let payload = [UInt8](repeating: 117, count: Int(boundary)) + Array("persisted\n".utf8)
        precondition(fs.replace(file, from: payload.span, now: now))
        precondition(read(fs, fs.stat(file.inode)!, 0, payload.count) == payload)
        precondition(fs.usage()!.free + 14 * (b / fs.fragmentSize) == empty.free)
    }

    private static func timestamps(_ fs: UFS2<Disk>, _ disk: Disk, now: UInt64) {
        let file = fs.lookup("/dir/sub/nested".utf8Span.span)!
        let access: (UInt64, UInt64) = (1_600_000_000, 123_456_789)
        let modified: (UInt64, UInt64) = (1_650_000_000, 987_654_321)
        let change: (UInt64, UInt64) = (now, 333_222_111)
        let invalid: (UInt64, UInt64) = (0, 1_000_000_000)
        let before = disk.writes
        precondition(!fs.setTimes(file, access: invalid, modified: modified, now: change))
        precondition(!fs.setTimes(file, access: access, modified: invalid, now: change))
        precondition(!fs.setTimes(file, access: access, modified: modified, now: invalid))
        precondition(fs.setTimes(file, access: nil, modified: nil, now: change))
        precondition(disk.writes == before && fs.writable())
        precondition(fs.setTimes(file, access: access, modified: (modified.0, 999_999_999), now: change))
        // Reuse the original handle. An omitted field must retain its
        // latest value from disk, including fractions of a second.
        precondition(fs.setTimes(file, access: nil, modified: modified, now: change))
        let alias = fs.lookup("/dir/sub/hard".utf8Span.span)!
        precondition(alias.atime == access.0 && alias.atimeNanos == access.1)
        precondition(alias.mtime == modified.0 && alias.mtimeNanos == modified.1)
        precondition(fs.setTimes(file, access: access, modified: nil, now: change))
        let link = fs.lookup("/dir/short".utf8Span.span, follow: false)!
        precondition(fs.setTimes(link, access: nil, modified: access, now: change))
        let directory = fs.lookup("/dir/sub".utf8Span.span)!
        precondition(fs.setTimes(directory, access: nil, modified: access, now: change))
        let fresh = UFS2(disk)!
        precondition(fresh.stat(link.inode)?.mtimeNanos == access.1)
        precondition(fresh.stat(directory.inode)?.mtime == access.0)
        precondition(fresh.lookup("/dir/short".utf8Span.span)?.mtimeNanos == modified.1)
    }

    // The VM test is the only caller that publishes edited images.
    // Always use fresh siblings of the original private newfs fixtures.
    private static func writes(_ path: String) throws {
        let url = URL(fileURLWithPath: path)
        let original = try Data(contentsOf: url)
        try pairedOverwrites(original, at: url.appendingPathExtension("pair"))
        let disk = Disk(original)
        let fs = UFS2(disk)!
        precondition(fs.writable())
        let now: UInt64 = 1_700_000_000
        let home = fs.lookup("/dir".utf8Span.span)!
        let big = fs.lookup("/hard".utf8Span.span)!
        let sparse = fs.lookup("/sparse".utf8Span.span)!
        func create(_ name: String) -> UFSInode? {
            fs.create(home, name.utf8Span.span, mode: 0o640, uid: 41, gid: 42, now: now)
        }
        for name in ["", ".", "..", "bad/name", "bad\0name", "data", String(repeating: "a", count: 256)] {
            precondition(create(name) == nil)
        }
        let marker = "changed across an indirect block"
        precondition(fs.write(big, offset: .max, from: marker.utf8Span.span, now: now) == nil)
        precondition(disk.writes == 0)
        // Corrupting the inode group's check-hash must reject mutation.
        let cg = sb + 12
        let cgFragment = (0..<4).reduce(0) { $0 | Int(original[cg + $1]) << ($1 * 8) }
        let ipg = (0..<4).reduce(0) { $0 | Int(original[sb + 184 + $1]) << ($1 * 8) }
        let fpg = (0..<4).reduce(0) { $0 | Int(original[sb + 188 + $1]) << ($1 * 8) }
        let bad = (cgFragment + Int(home.inode) / ipg * fpg) * Int(fs.fragmentSize) + 132
        disk.data[bad] ^= 1
        precondition(create("fail") == nil && disk.writes == 0)
        disk.data[bad] ^= 1
        pressure(fs, disk, home, now: now)
        indirect(fs, disk, now: now)
        precondition(fs.write(sparse, offset: 0, from: marker.utf8Span.span, now: now) == marker.utf8.count)
        precondition(read(fs, fs.stat(sparse.inode)!, 0, 4) == Array("chan".utf8))
        // Crossing from the first to second indirect page on the 4 KiB
        // case also exercises the partial-sector read/modify/write path.
        let offset: UInt64 = 524 * 4096 - 3
        precondition(fs.write(big, offset: offset, from: marker.utf8Span.span, now: now) == marker.utf8.count)
        let before = fs.usage()!
        let file = create("persist")!
        precondition(create("persist") == nil)
        precondition(fs.write(file, offset: 1, from: "abc".utf8Span.span, now: now) == 3)
        precondition(fs.write(file, offset: fs.blockSize * 2 + 9,
                              from: "tail".utf8Span.span, now: now) == 4)
        let expanded = fs.stat(file.inode)!
        let after = fs.usage()!
        precondition(before.blocks == after.blocks && before.files == after.files && before.available == after.available + 1)
        precondition(before.free == after.free + expanded.blocks / (fs.fragmentSize / 512))
        let contents = read(fs, expanded, 0, Int(expanded.size))!
        precondition(contents.prefix(4).elementsEqual([0, 97, 98, 99]))
        precondition(contents.dropFirst(4).dropLast(4).allSatisfy { $0 == 0 })
        precondition(contents.suffix(4).elementsEqual("tail".utf8))
        precondition(fs.truncate(file, size: 2, now: now))
        precondition(fs.truncate(file, size: 4, now: now))
        precondition(read(fs, fs.stat(file.inode)!, 0, 4) == [0, 97, 0, 0])
        precondition(fs.truncate(file, size: 0, now: now))
        precondition(fs.stat(file.inode)?.blocks == 0)
        precondition(fs.replace(file, from: "written by SwiftBSD\n".utf8Span.span, now: now))
        // Force additional directory sectors, crossing fragments with the
        // smallest block geometry.
        for i in 0..<64 { precondition(create("item-\(i)") != nil) }
        // Same-sector rename, expanding a name, and replacing a file
        // across sectors must preserve the source inode and release the
        // last destination link. A reused number invalidates the old handle.
        func rename(_ from: String, _ to: String) -> Bool {
            fs.rename(home, from.utf8Span.span, to: to.utf8Span.span, now: now + 1)
        }
        let victim = fs.lookup("/dir/item-0".utf8Span.span)!
        let final = fs.lookup("/dir/item-62".utf8Span.span)!
        precondition(fs.truncate(victim, size: 13 * fs.blockSize + 3, now: now))
        precondition(fs.replace(final, from: "replacement".utf8Span.span, now: now))
        precondition(!rename("missing", "item-0") && !rename("item-62", ".."))
        precondition(rename("item-62", "item-62") && rename("item-62", "item-0"))
        precondition(fs.lookup("/dir/item-62".utf8Span.span) == nil)
        precondition(fs.lookup("/dir/item-0".utf8Span.span)?.inode == final.inode)
        precondition(fs.stat(victim.inode) == nil)
        let reused = create("reuse")!
        precondition(reused.inode == victim.inode && reused.generation != victim.generation)
        precondition(!fs.setTimes(victim, access: (10, 20), modified: nil, now: (now, 0)))
        precondition(!fs.truncate(victim, size: 1, now: now))
        precondition(fs.truncate(reused, size: fs.blockSize * 14, now: now))
        precondition(fs.remove(home, "reuse".utf8Span.span, now: now))
        precondition(!fs.remove(home, "reuse".utf8Span.span, now: now))
        let long = String(repeating: "x", count: 255)
        precondition(rename("item-0", long) && rename(long, "final"))
        precondition(fs.lookup("/dir/final".utf8Span.span)?.mtime == now)
        precondition(fs.remove(home, "extra".utf8Span.span, now: now))
        precondition(fs.lookup("/dir/retained".utf8Span.span)?.links == 1)
        let folder = fs.mkdir(home, "sub".utf8Span.span, mode: 0o750, uid: 0, gid: 0, now: now)!
        precondition(fs.lookup("/dir/sub/..".utf8Span.span)?.inode == home.inode)
        precondition(fs.lookup("/dir/sub/.".utf8Span.span)?.inode == folder.inode)
        precondition(!fs.remove(home, "sub".utf8Span.span, now: now))
        precondition(!rename("final", "sub") && !rename("sub", "final"))
        let nested = fs.create(folder, "nested".utf8Span.span, mode: 0o600, uid: 0, gid: 0, now: now)!
        precondition(fs.replace(nested, from: "child".utf8Span.span, now: now))
        precondition(!fs.rmdir(home, "sub".utf8Span.span, now: now))
        precondition(fs.mkdir(folder, "gone".utf8Span.span, mode: 0o755, uid: 0, gid: 0, now: now) != nil)
        precondition(fs.rmdir(folder, "gone".utf8Span.span, now: now))
        precondition(fs.stat(folder.inode)?.links == 2)
        // Exercise desktop package staging and publication. Hard links
        // must share one inode, symlinks both inline and external payloads.
        precondition(!fs.link(folder, in: home, "alias".utf8Span.span, now: now))
        precondition(fs.link(nested, in: home, "alias".utf8Span.span, now: now))
        precondition(!fs.link(nested, in: home, "alias".utf8Span.span, now: now))
        precondition(fs.stat(nested.inode)?.links == 2)
        precondition(fs.setattr(nested, mode: 0o751, uid: 51, gid: 52, now: now))
        precondition(fs.lookup("/dir/alias".utf8Span.span)?.mode == 0o100751)
        precondition(fs.rename(home, "alias".utf8Span.span, into: folder, to: "hard".utf8Span.span, now: now))
        precondition(fs.lookup("/dir/alias".utf8Span.span) == nil)
        precondition(fs.lookup("/dir/sub/hard".utf8Span.span)?.inode == nested.inode)
        for length in [1, 119, 120, 512, 1023] {
            let bytes = Array(repeating: UInt8(97), count: length)
            let node = fs.symlink(home, "temp".utf8Span.span, target: bytes.span, uid: 0, gid: 0, now: now)!
            precondition(node.symlink && read(fs, node, 0, 1024) == bytes)
            precondition(fs.remove(home, "temp".utf8Span.span, now: now))
            precondition(fs.stat(node.inode) == nil)
        }
        let path = String(repeating: "/", count: 600) + "dir/sub/nested"
        for (name, target) in [("short", "sub/hard"), ("long", path)] {
            precondition(fs.symlink(home, "temp".utf8Span.span, target: target.utf8Span.span,
                                    uid: 0, gid: 0, now: now) != nil)
            precondition(rename("temp", name))
            precondition(fs.lookup("/dir/\(name)".utf8Span.span)?.inode == nested.inode)
        }
        for name in ["", "a\0b", String(repeating: "x", count: 1024)] {
            precondition(fs.symlink(home, "temp".utf8Span.span, target: name.utf8Span.span,
                                    uid: 0, gid: 0, now: now) == nil)
        }
        // Move a nonempty directory, rejecting cycles and replacement
        // of a nonempty target. Check both parents and the child's "..".
        let relocated = fs.mkdir(home, "old".utf8Span.span, mode: 0o755, uid: 0, gid: 0, now: now)!
        precondition(fs.link(fs.stat(nested.inode)!, in: relocated, "inside".utf8Span.span, now: now))
        precondition(!rename("old", "sub"))
        precondition(!fs.rename(home, "old".utf8Span.span, into: relocated, to: "bad".utf8Span.span, now: now))
        precondition(!fs.rename(fs.stat(2)!, "dir".utf8Span.span, into: relocated, to: "bad".utf8Span.span, now: now))
        let other = fs.mkdir(folder, "target".utf8Span.span, mode: 0o755, uid: 0, gid: 0, now: now)!
        precondition(rename("old", "stage"))
        let links = fs.stat(home.inode)!.links
        precondition(fs.rename(home, "stage".utf8Span.span, into: folder, to: "target".utf8Span.span, now: now))
        precondition(fs.stat(other.inode) == nil && fs.stat(home.inode)!.links == links - 1)
        precondition(fs.lookup("/dir/sub/target/..".utf8Span.span)?.inode == folder.inode)
        precondition(fs.lookup("/dir/sub/target/inside".utf8Span.span)?.inode == nested.inode)
        precondition(fs.rename(folder, "target".utf8Span.span, into: home, to: "moved".utf8Span.span, now: now))
        precondition(fs.lookup("/dir/moved/..".utf8Span.span)?.inode == home.inode)
        precondition(fs.stat(home.inode)?.links == links && fs.stat(folder.inode)?.links == 2)
        precondition(fs.mkdir(home, "old".utf8Span.span, mode: 0o755, uid: 0, gid: 0, now: now) != nil)
        precondition(rename("moved", "old"))
        precondition(fs.stat(home.inode)?.links == links)
        // Exhaust the initial inode table prefix in the first group.
        for i in 64..<550 { precondition(create("item-\(i)") != nil) }
        let b = fs.blockSize
        let limit = (12 + b / 8) * b
        let triple = limit + (b / 8) * (b / 8) * b
        let huge = create("triple")!
        // A sparse write straddling the double/triple boundary requires
        // two data blocks, two double table blocks and three triple blocks.
        precondition(fs.write(huge, offset: triple - 1, from: "XY".utf8Span.span, now: now) == 2)
        // The allocated tail can be extended without reallocating any
        // of its three tables or writing an allocation bitmap.
        let beforeAppend = disk.writes
        precondition(fs.write(huge, offset: triple + 1, from: "Z".utf8Span.span, now: now) == 1)
        precondition(disk.writes - beforeAppend == 4)
        let mapped = fs.stat(huge.inode)!
        precondition(mapped.size == triple + 2 && mapped.blocks == 7 * b / 512)
        precondition(read(fs, mapped, Int(triple) - 3, 8) == [0, 0, 88, 89, 90])
        let large = create("multi")!
        // A single transaction spanning more than one cylinder group.
        // With 4 KiB blocks it also needs several double-indirect leaves.
        let count = disk.sectors >= 256 * 2048 ? 160 << 20 : 24 << 20
        let bytes = [UInt8](repeating: 90, count: count)
        let usage = fs.usage()!
        precondition(fs.replace(large, from: bytes.span, now: now))
        precondition(read(fs, fs.stat(large.inode)!, (16 << 20) - 1, 3) == [90, 90, 90])
        precondition(fs.truncate(large, size: 0, now: now))
        precondition(fs.usage()?.free == usage.free)
        // Repeat on a transport that can join adjacent filesystem
        // blocks into 128 KiB requests. The first run was capped at 64.
        precondition(disk.largestWrite == 65536)
        disk.maxWriteBytes = 131072
        precondition(fs.replace(large, from: bytes.span, now: now))
        precondition(disk.largestWrite == 131072)
        // Exhaustion has to be reported before any groups are dirtied.
        let writes = disk.writes
        if count == 24 << 20 {
            let impossible = [UInt8](repeating: 0, count: 64 << 20)
            precondition(!fs.replace(large, from: impossible.span, now: now))
        } else {
            precondition(fs.write(large, offset: UInt64(count), from: bytes.span, now: now) == nil)
        }
        precondition(disk.writes == writes && fs.writable())
        precondition(fs.stat(large.inode)?.size == UInt64(bytes.count))
        timestamps(fs, disk, now: now)
        let next = UFS2(disk)!
        precondition(next.writable() && fs.fsid == next.fsid)
        let persisted = next.lookup("/dir/persist".utf8Span.span)!
        precondition(persisted.uid == 41 && persisted.gid == 42 && persisted.mode == 0o100640)
        precondition(persisted.mtime == now && persisted.inode == file.inode)
        precondition(read(next, persisted, 0, 512) == Array("written by SwiftBSD\n".utf8))
        let hard = next.lookup("/link".utf8Span.span)!
        precondition(read(next, hard, Int(offset), marker.utf8.count) == Array(marker.utf8))
        precondition(next.lookup("/dir/item-63".utf8Span.span)?.size == 0)
        try disk.data.write(to: url.appendingPathExtension("swift"), options: .withoutOverwriting)
        // A failed barrier immediately after marking the filesystem dirty
        // leaves it read-only. Do not publish this second image.
        disk.failFlush = true
        precondition(!fs.truncate(file, size: 0, now: now))
        let failedWrites = disk.writes
        precondition(!fs.writable() && !UFS2(disk)!.writable() && create("refuse") == nil && disk.writes == failedWrites)
        print("UFS2 sparse and multi-group writes through triple indirection, block size \(fs.blockSize), cold reads and failure guards passed")
    }

    private static func pairedOverwrites(_ original: Data, at output: URL) throws {
        let seed = Disk(original)
        let fs = UFS2(seed)!
        precondition(fs.writable())
        let now: UInt64 = 1_700_000_100
        let parent = fs.lookup("/dir".utf8Span.span)!
        let left = fs.create(parent, "paired-left".utf8Span.span,
                             mode: 0o600, uid: 0, gid: 0, now: now)!
        let right = fs.create(parent, "paired-right".utf8Span.span,
                              mode: 0o600, uid: 0, gid: 0, now: now)!
        let zeros = [UInt8](repeating: 0, count: 512)
        precondition(fs.write(left, offset: 0, from: zeros.span, now: now) == 512)
        precondition(fs.write(right, offset: 0, from: zeros.span, now: now) == 512)
        let prepared = seed.data
        let a = [UInt8](repeating: 0xa5, count: 512)
        let b = [UInt8](repeating: 0x5a, count: 512)

        // Grouped edits keep the disk visibly dirty until the last barrier.
        // Cold readers use only disk bytes. No in-memory candidate survives
        // a failed second edit or a failed clean marker submission.
        for failure in 0...4 {
            let d = Disk(prepared)
            d.grouped = true
            let live = UFS2(d)!
            precondition(!live.canAppend(left, windows: 4)) // pre-write size is stale
            let tail = live.stat(left.inode)!
            precondition(live.canAppend(tail, windows: 4))
            precondition(live.canAppend(tail, windows: 4, interval: 512 * 1024))
            precondition(!live.canAppend(tail, windows: 4, interval: 384 * 1024))
            precondition(!live.canAppend(tail, windows: 4, interval: 1024 * 1024))
            precondition(live.write(left, offset: 512, from: a.span, now: now) == 512)
            precondition(live.writable() && !UFS2(Disk(d.data))!.writable())
            if failure == 1 { d.failWriteAt = d.writes + 1 }
            if failure == 2 { d.failFlushAt = d.flushes + 1 }
            let n = live.write(right, offset: 512, from: b.span, now: now)
            if failure == 1 || failure == 2 {
                precondition(n == nil && d.checkpoint() && !UFS2(Disk(d.data))!.writable())
                continue
            }
            precondition(n == 512 && d.checkpoint(10) && !UFS2(Disk(d.data))!.writable())
            if failure == 3 { d.failWriteAt = d.writes + 1 }
            if failure == 4 { d.failFlushAt = d.flushes + 1 }
            d.ticks = 10
            precondition(d.checkpoint(10) == (failure == 0))
            let writes = d.writes
            precondition(d.checkpoint() && d.writes == writes)
            let cold = UFS2(Disk(d.data))!
            precondition(cold.writable() == (failure != 3))
            if failure == 0 {
                precondition(cold.stat(left.inode)?.size == 1024 && cold.stat(right.inode)?.size == 1024)
                precondition(cold.usage()?.free == live.usage()?.free)
            }
        }
        print("UFS2 grouped growth, checkpoint and fault ordering passed")

        func attempt(writeFailure: Int? = nil, flushFailure: Int? = nil) -> Disk {
            let disk = Disk(prepared)
            disk.failWriteAt = writeFailure
            disk.failFlushAt = flushFailure
            let current = UFS2(disk)!
            precondition(current.writeExistingSectorPair(left, offset: 1, from: a.span,
                                                          right, offset: 0, from: b.span, now: now + 1) == .unavailable)
            precondition(disk.writes == 0 && disk.flushes == 0)
            precondition(current.writeExistingSectorPair(left, offset: 0, from: a.span,
                                                          left, offset: 0, from: b.span, now: now + 1) == .unavailable)
            precondition(disk.writes == 0 && disk.flushes == 0)
            let hole = current.lookup("/sparse".utf8Span.span)!
            precondition(current.writeExistingSectorPair(hole, offset: 0, from: a.span,
                                                          right, offset: 0, from: b.span, now: now + 1) == .unavailable)
            precondition(disk.writes == 0 && disk.flushes == 0)
            let result = current.writeExistingSectorPair(left, offset: 0, from: a.span,
                                                          right, offset: 0, from: b.span, now: now + 1)
            precondition(result == (writeFailure == nil && flushFailure == nil ? .committed : .failed))
            return disk
        }

        // A group commit may finish the follower's data first. Exercise
        // every barrier, both inode writes and the final clean transition.
        func batch(writeFailure: Int? = nil, flushFailure: Int? = nil) -> Disk {
            let disk = Disk(prepared)
            let current = UFS2(disk)!
            disk.failWriteAt = writeFailure
            disk.failFlushAt = flushFailure
            typealias Root = UFS2<Disk>
            let leader = Root.Overwrite(file: left, offset: 0, count: 512)
            var offers = Root.Overwrites(repeating: nil)
            offers[0] = .init(file: right, offset: 0, count: 512)
            offers[1] = leader // duplicate inode
            offers[2] = .init(file: right, offset: 512, count: 512) // growth
            let result = current.overwriteBatch(leader: 3, first: leader, now: now + 1,
                                                gather: { offers }, transfer: { sectors in
                precondition(disk.data[sb + 209] == 0 && disk.flushes == 1)
                precondition(sectors[0] != 0 && sectors[3] != 0 && sectors[0] != sectors[3])
                precondition(sectors[1] == 0 && sectors[2] == 0)
                let follower = disk.write(sectors[0], from: b.span)
                let first = disk.write(sectors[3], from: a.span)
                return first && follower
            })
            precondition(result == (writeFailure == nil && flushFailure == nil ? .committed : .failed))
            return disk
        }
        let group = batch()
        precondition(group.writes == 6 && group.flushes == 4 && UFS2(group)!.writable())
        let reopened = UFS2(group)!
        precondition(read(reopened, reopened.stat(left.inode)!, 0, 512) == a)
        precondition(read(reopened, reopened.stat(right.inode)!, 0, 512) == b)
        for i in 1...6 {
            let disk = batch(writeFailure: i)
            precondition(disk.data[sb + 209] == (i == 1 ? 1 : 0))
        }
        for i in 1...4 {
            let disk = batch(flushFailure: i)
            precondition(disk.data[sb + 209] == (i == 4 ? 1 : 0))
            if i == 4 { precondition(disk.data == group.data) }
        }

        let committed = attempt()
        precondition(committed.writes == 6 && committed.flushes == 4)
        let cold = UFS2(committed)!
        precondition(cold.writable())
        precondition(read(cold, cold.stat(left.inode)!, 0, 512) == a)
        precondition(read(cold, cold.stat(right.inode)!, 0, 512) == b)
        precondition(cold.stat(left.inode)?.mtime == now + 1)
        precondition(cold.stat(right.inode)?.mtime == now + 1)
        try committed.data.write(to: output, options: .withoutOverwriting)

        // All failures before the final metadata flush leave the marker
        // dirty. The clean-marker flush is safe to retry because both data
        // and inode updates have already been flushed by that point.
        for n in 2...5 {
            let disk = attempt(writeFailure: n)
            disk.failWriteAt = nil
            precondition(disk.data[sb + 209] == 0 && !UFS2(disk)!.writable())
            if n == 3 && fs.blockSize == 32768 {
                try disk.data.write(to: output.appendingPathExtension("dirty"),
                                    options: .withoutOverwriting)
            }
        }
        let failedBegin = attempt(writeFailure: 1)
        failedBegin.failWriteAt = nil
        precondition(failedBegin.data[sb + 209] == 1 && UFS2(failedBegin)!.writable())
        let failedClean = attempt(writeFailure: 6)
        failedClean.failWriteAt = nil
        precondition(failedClean.data[sb + 209] == 0 && !UFS2(failedClean)!.writable())
        for n in 1...3 {
            let disk = attempt(flushFailure: n)
            disk.failFlushAt = nil
            precondition(disk.data[sb + 209] == 0 && !UFS2(disk)!.writable())
        }
        let failedCleanFlush = attempt(flushFailure: 4)
        failedCleanFlush.failFlushAt = nil
        let safe = UFS2(failedCleanFlush)!
        precondition(read(safe, safe.stat(left.inode)!, 0, 512) == a)
        precondition(read(safe, safe.stat(right.inode)!, 0, 512) == b)
        print("UFS2 paired existing-sector overwrite ordering and failure guards passed")
    }

    static func main() throws {
        let image = fixture()
        reads(image)
        malformed(image)
        partitions(image)
        var args = CommandLine.arguments.dropFirst()
        while let path = args.popFirst() {
            if path == "--write-newfs" {
                try writes(args.removeFirst())
            } else if path == "--newfs" {
                precondition(args.count == 3)
                for size: UInt64 in [4096, 32768, 65536] { try newfs(args.removeFirst(), size: size) }
            } else {
                try release(path)
            }
        }
        print("UFS2 tests passed")
    }
}
