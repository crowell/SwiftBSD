import Foundation

// Read-only source. Simulate lost sectors and stale checksums in the
// callback's copy, without changing the FreeBSD-created disk image.
private final class Disk {
    private let file: FileHandle
    let sectors: UInt64
    var bad = Set<UInt64>()
    var lost = Set<UInt64>()
    var lastRead: UInt64 = 0
    var requests = 0

    init(_ path: String) throws {
        file = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        sectors = try file.seekToEnd() / 512
    }

    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        precondition(bytes.count > 0 && bytes.count <= 65536 && bytes.count % 512 == 0)
        precondition(sector < sectors && UInt64(bytes.count / 512) <= sectors - sector)
        requests += 1
        lastRead = sector
        if lost.contains(sector) { return false }
        try! file.seek(toOffset: sector * 512)
        let data = [UInt8](try! file.read(upToCount: bytes.count)!)
        precondition(data.count == bytes.count)
        for i in 0..<bytes.count { bytes[i] = data[i] }
        for id in bad where id >= sector && id - sector < UInt64(bytes.count / 512) {
            bytes[Int(id - sector) * 512 + 120] ^= 1
        }
        return true
    }

    func open() -> ZFS? { ZFS.open(sectors: sectors, read: read) }

    func contents(_ pool: ZFS, _ path: String, at offset: UInt64 = 0, count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0xfe, count: count)
        var span = bytes.mutableSpan
        guard let n = pool.read(path.utf8Span.span, offset: offset, into: &span, read: read) else { return nil }
        precondition(n <= count && bytes[n...].allSatisfy { $0 == 0xfe })
        return Array(bytes.prefix(n))
    }
}

@main
struct ZFSTests {
    private static func words(_ values: UInt64...) -> [UInt8] {
        values.flatMap { x in (0..<8).map { UInt8(truncatingIfNeeded: x >> (8 * $0)) } }
    }

    private static func checksums() {
        // Independent SHA-256 vectors in ZFS's four-word disk order.
        let zero = [UInt8](repeating: 0, count: 512)
        let hash = words(0x076a27c79e5ace2a, 0x3d47f9dd2e83e4ff, 0x6ea8872b3c2218f6, 0x6c92b89b55f36560)
        precondition(ZFSBlock.checksum(8, zero.span, hash.span))
        precondition(!ZFSBlock.checksum(7, zero.span, hash.span))
        precondition(!ZFSBlock.checksum(2, zero.span, zero.span))
        var label = [UInt8](repeating: 0, count: 1024 - 40)
        label += words(0x0210da7ab10c7a11, 0x18abc050da7462c1, 0xf78994c517a42b18,
                       0x2420d7d33512a211, 0x956ea705f862feb4)
        precondition(ZFSBlock.label(label.span, offset: 0x100004000))
        precondition(!ZFSBlock.label(label.span, offset: 0x4000))
        label[1023] ^= 1
        precondition(!ZFSBlock.label(label.span, offset: 0x100004000))
        var data = (0..<512).map { UInt8(truncatingIfNeeded: $0) }
        let fletcher = words(0x40c03fbf00, 0xda342e27500, 0x214fa7f828a80, 0x3d9765c9f3c980)
        precondition(ZFSBlock.checksum(7, data.span, fletcher.span))
        data[0] ^= 1
        precondition(!ZFSBlock.checksum(7, data.span, fletcher.span))
    }

    private static func spanChecks() {
        let blank = [UInt8](repeating: 0, count: 80)
        for start in 0..<16 {
            for n in [0, 1, 15, 16, 17, 31, 32, 33, 64] {
                let reference = blank.span.extracting(0..<n)
                let range = start..<(start + n)
                precondition(reference.zfsEquals(blank.span.extracting(range)))
                precondition(blank.span.extracting(range).zfsZero)
                for i in range {
                    var changed = blank
                    changed[i] = 1
                    precondition(!reference.zfsEquals(changed.span.extracting(range)))
                    precondition(!changed.span.extracting(range).zfsZero)
                }
            }
        }
    }

    private static func spaceMaps() {
        func region(_ bytes: [UInt8], allocated: UInt64) -> UInt64? {
            ZFSIntent.unusedRegion(bytes.span, msShift: 25, ashift: 12, allocated: allocated)
        }
        // Two 16 MiB regions, with single-word entries in 4 KiB units.
        let second: UInt64 = 4096 << 16
        precondition(region(words(2 << 62, 0), allocated: 4096) == 32768)
        precondition(region(words(second), allocated: 4096) == 0)
        precondition(region(words(second, second | 0x8000), allocated: 0) == 0)
        precondition(region(words(second, second | 0x8000, 0), allocated: 4096) == nil)
        precondition(region(words((4095 << 16) | 1), allocated: 8192) == nil)
        precondition(region(words(8192 << 16), allocated: 4096) == nil)
        precondition(region(words(0x8000), allocated: 0) == nil)
        precondition(region(words(0), allocated: 0) == nil)
        precondition(region(words(3 << 62), allocated: 0) == nil)
        precondition(region([0, 0, 0], allocated: 0) == nil)

        // Pending two-word extents are absolute 512-byte sectors. Both
        // ends of a cross-boundary range must be excluded, even for frees.
        let sm2 = UInt64(3) << 62
        let free = UInt64(1) << 63
        let slab = UInt64(1) << 19
        var logs = ZFSIntent.LogRegions()
        precondition(logs.exclude(words(2 << 62, sm2, slab + 32768).span, msShift: 28, sectors: slab * 6))
        precondition(logs[0] == 0 && logs[1] == 2)
        precondition(logs.exclude(words(sm2 | (1 << 24), free | (2 * slab - 1)).span,
                                  msShift: 28, sectors: slab * 6))
        precondition(logs[1] == 0x8002 && logs[2] == 1)
        let run = (slab + 1) << 24
        precondition(logs.exclude(words(sm2 | run, 3 * slab - 1).span, msShift: 28, sectors: slab * 6))
        precondition(logs[2] == 0x8001 && logs[3] == .max && logs[4] == 1 && logs[5] == 0)
        // A 512 MiB metaslab conservatively groups each pair of regions.
        var grouped = ZFSIntent.LogRegions()
        precondition(grouped.exclude(words(sm2 | (1 << 24), 65535).span,
                                     msShift: 29, sectors: 2 * slab))
        precondition(grouped[0] == 3)
        for invalid in [words(0), words(sm2), words(sm2 | 1, 0),
                        words(sm2 | (1 << 24), slab - 1), [1, 2, 3]] {
            var rejected = ZFSIntent.LogRegions()
            precondition(!rejected.exclude(invalid.span, msShift: 28, sectors: slab))
        }
    }

    private static func compression() {
        func decode(_ block: [UInt8], _ count: Int = 14) -> [UInt8]? {
            var result = [UInt8](repeating: 0, count: count)
            var out = result.mutableSpan
            return ZFSBlock.decode(15, block.span, into: &out) ? result : nil
        }
        // Two literals and overlapping match at distance two followed by
        // five final literals. The length excludes the final padding.
        var data: [UInt8] = [0, 0, 0, 11, 0x23, 97, 98, 2, 0, 0x50, 49, 50, 51, 52, 53, 0]
        precondition(decode(data) == Array("ababababa12345".utf8))
        precondition(decode(data, 13) == nil && decode(data, 15) == nil)
        for end in 0..<15 { precondition(decode(Array(data.prefix(end))) == nil) }
        data[7] = 0
        precondition(decode(data) == nil)
        data[7] = 3
        precondition(decode(data) == nil)
        precondition(decode([0, 0, 0, 2, 0xf0, 0xff]) == nil)
        precondition(decode([255, 255, 255, 255]) == nil)
    }

    private static func bounds() {
        func fail(_ sector: UInt64, _ bytes: inout MutableSpan<UInt8>) -> Bool {
            fatalError("invalid geometry reached disk")
        }
        for size: UInt64 in [0, 9216, .max] {
            precondition(ZFS.open(sectors: size, read: fail) == nil)
        }
        let blank = [UInt8](repeating: 0, count: 512)
        precondition(ZFSNode(blank.span, at: 0) == nil)
        var invalid = [UInt8](repeating: 255, count: 512)
        precondition(ZFSNode(invalid.span, at: 0) == nil)
        invalid[12] = 0
        invalid[3] = 1
        precondition(ZFSNode(invalid.span, at: 0) == nil)
        precondition(ZFS.open(sectors: 262144) { _, output in
            output.update(repeating: 0)
            return true
        } == nil)
    }

    private static func allocation() {
        func blocks(_ value: UInt64, inBytes: Bool) -> UInt64? {
            var data = [UInt8](repeating: 0, count: 512)
            data[0] = 19
            data[7] = inBytes ? 1 : 0
            data.replaceSubrange(24..<32, with: words(value))
            return ZFSNode(data.span, at: 0)!.allocatedBlocks
        }
        precondition(blocks(0, inBytes: true) == 1)
        precondition(blocks(8, inBytes: false) == 9)
        precondition(blocks(4096, inBytes: true) == 9)
        precondition(blocks(4096 + 255, inBytes: true) == 9)
        precondition(blocks(4096 + 256, inBytes: true) == 10)
        precondition(blocks(.max, inBytes: false) == nil)
    }

    private static func bootReads(_ disk: Disk, sample: [UInt8]) {
        guard var pool = disk.open() else { fatalError("boot pool not readable") }
        func load(_ n: Int, expect: Bool) -> [UInt8] {
            var data = [UInt8](repeating: 0xfe, count: n)
            var span = data.mutableSpan
            let ok = pool.readExact("/boot/raw".utf8Span.span, into: &span, read: disk.read)
            precondition(ok == expect)
            return data
        }

        let start = disk.requests
        precondition(load(sample.count, expect: true) == sample)
        let first = disk.requests - start
        precondition(load(sample.count, expect: true) == sample)
        let second = disk.requests - start - first
        precondition(second > 0 && second < first)
        // A warm metadata cache cannot mask damage to file contents.
        disk.bad = [disk.lastRead]
        _ = load(sample.count, expect: false)
        disk.bad = []
        for n in [sample.count - 1, sample.count + 1] {
            precondition(load(n, expect: false).allSatisfy { $0 == 0xfe })
        }
    }

    private static func directories(_ disk: Disk) {
        var pool = disk.open()!
        precondition(pool.totalBytes > pool.usedBytes && pool.usedBytes > 0)
        precondition(pool.info("/".utf8Span.span, read: disk.read)?.directory == true)
        precondition(pool.info("/boot".utf8Span.span, read: disk.read)?.directory == true)
        precondition(pool.info("/boot/raw".utf8Span.span, read: disk.read)?.regular == true)
        for path in ["/boot/empty", "/boot/sparse", "/boot/data", "/boot/raw"] {
            let file = pool.info(path.utf8Span.span, read: disk.read)!
            print("ALLOCATION \(path) \(file.size) \(file.allocatedBlocks!)")
        }
        var names = Set<String>()
        precondition(pool.visit(in: "/boot".utf8Span.span, read: disk.read) { name, file in
            var bytes = [UInt8]()
            for i in 0..<name.count { bytes.append(name[i]) }
            precondition(file.links > 0 && names.insert(String(decoding: bytes, as: UTF8.self)).inserted)
            return true
        })
        precondition(names == ["marker", "data", "link", "sparse", "raw", "empty",
                              "a-name-long-enough-to-force-a-fat-zap-directory-on-disk"])
        var visits = 0
        precondition(pool.visit(in: "/boot".utf8Span.span, read: disk.read) { _, _ in
            visits += 1
            return false
        })
        precondition(visits == 1)
        let link = pool.info("/boot/link".utf8Span.span, read: disk.read)!
        precondition(link.symlink && link.size == 4)
        var target = [UInt8](repeating: 0, count: 4)
        var output = target.mutableSpan
        precondition(pool.readLink(link, into: &output, read: disk.read) == 4)
        precondition(target == Array("data".utf8))
    }

    private static func fixture(_ disk: Disk, sample: [UInt8]) {
        bootReads(disk, sample: sample)
        directories(disk)
        guard let pool = disk.open() else { fatalError("FreeBSD pool not readable") }
        precondition(pool.poolGUID != 0 && pool.txg > 0)
        for name in ["/boot/data", "/boot/raw", "/boot/a-name-long-enough-to-force-a-fat-zap-directory-on-disk"] {
            precondition(pool.fileSize(name.utf8Span.span, read: disk.read) == UInt64(sample.count))
            precondition(disk.contents(pool, name, count: sample.count + 11) == sample)
            precondition(disk.contents(pool, name, at: 131069, count: 27) == Array(sample[131069..<131096]))
            precondition(disk.contents(pool, name, at: .max, count: 1) == [])
        }
        precondition(disk.contents(pool, "/boot/marker", count: 512) == Array("SwiftBSD on FreeBSD ZFS\n".utf8))
        precondition(disk.contents(pool, "/boot/empty", count: 512) == [])
        precondition(disk.contents(pool, "/boot/sparse", at: 131069, count: 6) == [0, 0, 0, 0, 1, 2])
        for path in ["", "/", "boot/raw", "/boot", "/boot/raw/", "/boot/link", "/boot/../boot/raw",
                     "/boot/unknown", "/boot/raw\0", "/boot/" + String(repeating: "x", count: 256)] {
            precondition(disk.contents(pool, path, count: 1) == nil)
        }

        // Corrupt the last transfer of the first raw record (one DVA).
        precondition(disk.contents(pool, "/boot/raw", count: 1) == [0])
        disk.bad = [disk.lastRead]
        precondition(disk.contents(pool, "/boot/raw", count: 1) == nil)
        disk.bad = []

        // First label/config damage, loss of all four rings, then loss of
        // every config. Check each redundant copy can be used on its own.
        let labels = [UInt64(0), 512, disk.sectors - 1024, disk.sectors - 512]
        for keep in labels {
            disk.bad = Set(labels.filter { $0 != keep }.map { $0 + 32 })
            precondition(disk.open()?.txg == pool.txg)
        }
        disk.bad = Set(labels.map { $0 + 32 })
        precondition(disk.open() == nil)
        disk.bad = Set(labels.map { $0 + 256 + (pool.txg % 32) * 8 })
        precondition(disk.open()?.txg != pool.txg)
        disk.bad = []
        disk.lost = Set(labels.map { $0 + 256 })
        precondition(disk.open() == nil)
        disk.lost = []

        guard let root = ZFSVdev.select(sectors: disk.sectors, read: disk.read)?.root else {
            fatalError("no root block")
        }
        let copies = (0..<3).filter { root.raw.span.zfs64(16 * $0) > 0 }
            .map { 8192 + root.raw.span.zfs64(16 * $0 + 8) }
        precondition(copies.count >= 2)
        disk.bad = [copies[0]]
        precondition(disk.open()?.txg == pool.txg)
        disk.bad = Set(copies)
        precondition(disk.open() == nil)
    }

    static func main() throws {
        checksums()
        spanChecks()
        compression()
        spaceMaps()
        bounds()
        allocation()
        print("ZFS checksum, LZ4 and bounds checks passed")
        if CommandLine.arguments.count == 1 { return }
        precondition(CommandLine.arguments.count == 3)
        let sample = (0..<(251 * 2141)).map { UInt8($0 % 251) }
        fixture(try Disk(CommandLine.arguments[1]), sample: sample)
        let nested = try Disk(CommandLine.arguments[2])
        guard let boot = nested.open() else { fatalError("nested bootfs not readable") }
        precondition(nested.contents(boot, "/sample", count: sample.count) == sample)
        print("FreeBSD ZFS root and nested bootfs, file bytes and corruption checks passed")
    }
}
