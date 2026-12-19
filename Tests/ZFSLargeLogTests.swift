import Foundation

// Only the private, unpartitioned 32 GiB scratch pool made by
// zfs_write.py --large-log. Never open a device or a caller's image.
private final class LargePool {
    private let file: FileHandle
    let sectors: UInt64 = 32 << 21

    init() throws {
        let url = URL(fileURLWithPath: "swiftwrite.img")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        precondition(attrs[.type] as? FileAttributeType == .typeRegular)
        file = try FileHandle(forUpdating: url)
        let length = try file.seekToEnd()
        precondition(length == sectors * 512)
    }

    func read(_ sector: UInt64, _ bytes: inout MutableSpan<UInt8>) -> Bool {
        precondition(sector < sectors && UInt64(bytes.count) <= (sectors - sector) * 512)
        try! file.seek(toOffset: sector * 512)
        let block = [UInt8](try! file.read(upToCount: bytes.count)!)
        precondition(bytes.count == block.count)
        for i in block.indices { bytes[i] = block[i] }
        return true
    }

    func write(_ sector: UInt64, _ bytes: Span<UInt8>) -> Bool {
        precondition(sector >= 8192 && sector < sectors - 1024 && sector % 8 == 0)
        precondition(UInt64(bytes.count) <= (sectors - 1024 - sector) * 512)
        try! file.seek(toOffset: sector * 512)
        let data = Data((0..<bytes.count).map { bytes[$0] })
        try! file.write(contentsOf: data)
        return true
    }

    func flush() -> Bool { try! file.synchronize(); return true }
    func open() -> ZFS { ZFS.open(sectors: sectors, read: read)! }
}

@main
struct ZFSLargeLogTests {
    static func main() throws {
        let disk = try LargePool()
        var pool = disk.open()
        let path = "/root/swiftbsd-legacy".utf8Span.span
        print("ZIL capacity", pool.transactionCapacity, "pending", pool.pendingTransactions)
        if CommandLine.arguments[1] == "generate" {
            precondition(pool.pendingTransactions == 0 && pool.transactionCapacity == 1_048_575)
            let file = pool.create(path, mode: 0o640, uid: 0, gid: 0, read: disk.read,
                                   write: disk.write, flush: disk.flush)!
            // This creates the fixture only. Buffer the million old
            // one-byte updates, synchronizing at each 64 KiB boundary.
            for i in 1..<1_048_574 {
                let bytes = [UInt8(truncatingIfNeeded: i)]
                precondition(pool.write(file, offset: UInt64(i - 1), from: bytes.span,
                                        read: disk.read, write: disk.write, flush: { true }))
                if i % 65536 == 0 { precondition(disk.flush()) }
            }
            precondition(disk.flush() && pool.remainingTransactions == 1)
            return
        }

        precondition(pool.pendingTransactions == 1_048_574 && pool.transactionCapacity > 1_048_576)
        let file = pool.info(path, read: disk.read)!
        precondition(file.size == 1_048_573)
        let data = [UInt8](repeating: 0x41, count: 32768)
        precondition(pool.write(file, offset: file.size, from: data.span,
                                read: disk.read, write: disk.write, flush: disk.flush))
        // Exercise namespace chains with links above the old 20-bit limit.
        let link = "/root/large-link".utf8Span.span
        let target = "/root/large-target".utf8Span.span
        precondition(pool.link(path, to: link, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.rename(link, to: target, read: disk.read, write: disk.write, flush: disk.flush))
        var cold = disk.open()
        precondition(cold.info(link, read: disk.read) == nil)
        precondition(cold.info(target, read: disk.read)?.links == 2)
        var buf = [UInt8](repeating: 0, count: 32772)
        var output = buf.mutableSpan
        let n = cold.read(target, offset: file.size - 4, into: &output, read: disk.read)
        precondition(n == 32772 && buf == [250, 251, 252, 253] + data)
        print("ZIL verified", cold.pendingTransactions, "records after cold open")
    }
}
