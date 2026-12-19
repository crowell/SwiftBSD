import Foundation

// Used only by zfs_write.py --rotation with a freshly exported scratch pool.
// Apply each individual write to the medium so an interruption at any
// call boundary can be checked by a completely new reader.
private final class Medium {
    private let file: FileHandle
    private let sectors: UInt64
    var stopAt: Int?
    var calls = 0
    var switching = false
    var switched = false

    init() throws {
        let path = URL(fileURLWithPath: "swiftwrite.img")
        let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
        precondition(attrs[.type] as? FileAttributeType == .typeRegular)
        file = try FileHandle(forUpdating: path)
        sectors = try file.seekToEnd() / 512
        precondition(sectors == 4 << 21)
    }

    func open() -> ZFS { ZFS.open(sectors: sectors, read: read)! }

    func read(_ sector: UInt64, _ output: inout MutableSpan<UInt8>) -> Bool {
        precondition(sector < sectors && UInt64(output.count) <= (sectors - sector) * 512)
        try! file.seek(toOffset: sector * 512)
        let bytes = [UInt8](try! file.read(upToCount: output.count)!)
        guard bytes.count == output.count else { return false }
        for i in 0..<output.count { output[i] = bytes[i] }
        return true
    }

    func write(_ sector: UInt64, _ bytes: Span<UInt8>) -> Bool {
        precondition(sector >= 8192 && sector < sectors - 1024 && sector % 8 == 0)
        precondition(bytes.count == (switching ? 512 : calls == 0 ? 4096 : 8192))
        calls += 1
        if calls == stopAt { return false }
        try! file.seek(toOffset: sector * 512)
        try! file.write(contentsOf: Data((0..<bytes.count).map { bytes[$0] }))
        return true
    }

    func flush() -> Bool {
        calls += 1
        if calls == stopAt { return false }
        try! file.synchronize()
        return true
    }

    func atomic(_ sector: UInt64, _ bytes: Span<UInt8>) -> Bool {
        switching = true
        defer { switching = false }
        switched = write(sector, bytes)
        return switched
    }
}

@main
struct ZFSRotationTests {
    private static func check(_ existing: ZFS, _ disk: Medium, _ expected: String) {
        var pool = existing
        var output = [UInt8](repeating: 0, count: 64)
        var bytes = output.mutableSpan
        let n = pool.read("/root/live".utf8Span.span, offset: 0, into: &bytes, read: disk.read)!
        precondition(Array(output.prefix(n)) == Array(expected.utf8))
        precondition(pool.info("/root/gone".utf8Span.span, read: disk.read) == nil)
    }

    static func main() throws {
        let disk = try Medium()
        var pool = disk.open()
        precondition(pool.writable && pool.pendingTransactions == 0)
        let live = pool.create("/root/live".utf8Span.span, mode: 0o640, uid: 0, gid: 0,
                               read: disk.read, write: disk.write, flush: disk.flush)!
        let gone = pool.create("/root/gone".utf8Span.span, mode: 0o600, uid: 0, gid: 0,
                               read: disk.read, write: disk.write, flush: disk.flush)!
        func store(_ file: ZFSFile, _ offset: UInt64, _ text: String) {
            precondition(pool.write(file, offset: offset, from: Array(text.utf8).span,
                                    read: disk.read, write: disk.write, flush: disk.flush))
        }
        store(gone, 0, "obsolete")
        precondition(pool.unlink("/root/gone".utf8Span.span, read: disk.read, write: disk.write, flush: disk.flush))
        store(live, 128, "past EOF")
        precondition(pool.truncate(live, size: 0, read: disk.read, write: disk.write, flush: disk.flush))
        store(live, 0, "original")
        store(live, 0, "abcdefgh")
        store(live, 2, "xy")
        check(pool, disk, "abxyefgh")
        let original = pool.pendingTransactions
        precondition(original == 9)
        var stale = disk.open()
        for failure in 1...13 {
            disk.stopAt = disk.calls + failure
            disk.switched = false
            precondition(!pool.rotateLog(read: disk.read, write: disk.write,
                                         flush: disk.flush, replaceHead: disk.atomic))
            precondition(!pool.writable && disk.switched == (failure == 13))
            disk.stopAt = nil
            pool = disk.open()
            check(pool, disk, "abxyefgh")
            precondition(pool.pendingTransactions == (disk.switched ? 6 : original))
        }
        precondition(!stale.write(live, offset: 0, from: Array("unreachable".utf8).span,
                                  read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!stale.writable)
        // Alternate both ways, including erasing a retired suffix, and
        // append to each post-rotation log after a simulated power cycle.
        for generation in 0..<4 {
            for i in 0..<16 { store(live, 0, "step-\(generation)-\(i)") }
            store(live, 0, "done-\(generation)-ok")
            let old = pool.pendingTransactions
            let available = pool.remainingTransactions
            precondition(pool.rotateLog(read: disk.read, write: disk.write,
                                        flush: disk.flush, replaceHead: disk.atomic))
            precondition(pool.pendingTransactions < old - 10 && pool.remainingTransactions > available)
            check(pool, disk, "done-\(generation)-ok")
            pool = disk.open()
            check(pool, disk, "done-\(generation)-ok")
        }
        // A barrier can fail after a device has persisted only some
        // erases. Drop the first seven zeroes and keep later ones.
        for _ in 0..<32 { store(live, 0, "done-3-ok") }
        precondition(pool.rotateLog(read: disk.read, write: disk.write,
                                    flush: disk.flush, replaceHead: disk.atomic))
        store(live, 0, "done-3-ok")
        var erases = 0
        func reordered(_ sector: UInt64, _ bytes: Span<UInt8>) -> Bool {
            if bytes.zfsZero {
                erases += 1
                if erases <= 7 { return true }
            } else if erases != 0 { return false }
            return disk.write(sector, bytes)
        }
        precondition(!pool.rotateLog(read: disk.read, write: reordered,
                                     flush: disk.flush, replaceHead: disk.atomic))
        precondition(erases >= 32 && !pool.writable)
        pool = disk.open()
        check(pool, disk, "done-3-ok")
        precondition(pool.rotateLog(read: disk.read, write: disk.write,
                                    flush: disk.flush, replaceHead: disk.atomic))
        for _ in 0..<20 { store(live, 0, "done-3-ok") }
        check(disk.open(), disk, "done-3-ok")
        store(live, 9, "!")
        check(disk.open(), disk, "done-3-ok!")
        print("ZIL rotation checks passed")
    }
}
