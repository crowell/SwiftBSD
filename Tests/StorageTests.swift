#if STORAGE
import Foundation

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[offset + i]) << (8 * i) }
        return value
    }
}

extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

// Never open a disk. Pending writes become durable together on flush.
// An I/O failure takes the device offline, as the guest driver does.
enum VirtioBlock {
    static var sectors: UInt64 = 0
    private static var image = [UInt8](repeating: 0, count: 16 << 20)
    private static var pending: [(Int, [UInt8])] = []
    static var operations: [UInt64] = []
    static var failAt = 0

    static func initialize() {
        image.replaceSubrange(0..<16, with: "SwiftBSD Data v1".utf8)
        image.replaceSubrange(512..<520, with: "SBSDBNK1".utf8)
        var bytes = image.mutableSpan
        bytes.storeWord(32768, at: 16)
        bytes.storeWord(1, at: 520)
        // Independently computed zlib CRC32 values for the empty directory
        // and the first generation header produced by Tools/data-disk.py.
        bytes.storeWord(0x16d13407, at: 528)
        bytes.storeWord(0xe7e35a5a, at: 536)
    }

    static func start() -> Bool {
        sectors = 32768
        pending.removeAll()
        return true
    }

    static func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        guard sectors != 0 else { return false }
        let base = Int(sector) * 512
        for i in 0..<bytes.count { bytes[i] = image[base + i] }
        return true
    }

    private static func step(_ sector: UInt64) -> Bool {
        precondition(sectors != 0, "I/O attempted after device failure")
        operations.append(sector)
        if operations.count != failAt { return true }
        sectors = 0
        pending.removeAll()
        return false
    }

    static func write(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        precondition(sector > 0 && bytes.count <= 65536 && bytes.count % 512 == 0)
        guard step(sector) else { return false }
        pending.append((Int(sector) * 512, (0..<bytes.count).map { bytes[$0] }))
        return true
    }

    static func flush() -> Bool {
        guard step(0) else { return false }
        for (offset, data) in pending {
            image.replaceSubrange(offset..<(offset + data.count), with: data)
        }
        pending.removeAll()
        return true
    }

    static func checkSnapshot(updated: Bool) {
        // Fixed v1 fixture independently encoded with struct.pack and
        // zlib.crc32. A round trip through the Swift reader alone could
        // miss a matching change in both the reader and the writer.
        let start = (updated ? 16385 : 1) * 512
        let bytes = image.span
        precondition(bytes.littleWord(at: start + 8) == (updated ? 4 : 3))
        precondition(bytes.littleWord(at: start + 16) == (updated ? 0x8741698c : 0xa9048c26))
        precondition(bytes.littleWord(at: start + 24) == (updated ? 0x20e98e54 : 0x96610e6f))
        precondition(bytes.littleWord(at: start + 512 + 40) == (updated ? 0x6be34445 : 0x3f5dd4e5))
    }
}

@main
struct StorageTests {
    // A new process for each latched failure, with no kernel reset hook.
    static func main() throws {
        let args = CommandLine.arguments
        if args.count == 2 {
            scenario(args[1])
            return
        }
        for name in ["success", "create", "truncate", "rename", "full"] + (1...7).map(String.init) {
            let test = Process()
            test.executableURL = URL(fileURLWithPath: args[0])
            test.arguments = [name]
            try test.run()
            test.waitUntilExit()
            precondition(test.terminationStatus == 0, "Storage scenario failed: \(name)")
        }
        print("Storage commit, rollback, failure isolation and remount tests passed")
    }

    private static var files = DataVolume.Files(repeating: TemporaryFile())
    private static var payload = DataVolume.Payload(repeating: 0)

    private static func scenario(_ name: String) {
        VirtioBlock.initialize()
        precondition(Filesystem.mountData())
        var fs = Filesystem()
        func text(_ address: Int, _ value: String) -> UInt64 {
            let bytes = Array(value.utf8) + [0]
            UserSpace.memory.replaceSubrange(address..<(address + bytes.count), with: bytes)
            return UInt64(address)
        }
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> ResultCode? {
            fs.call(UserFrame(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: n))
        }
        let path = text(1, "/data/file"), other = text(32, "/data/other")
        // No symlink record exists in Data v1. Never serialize a link as
        // a regular file or create an entry which disappears on reboot.
        precondition(call(57, path, other) == .error(45) && fs.dataUsage.used == 0)
        #if XFCE
        if name == "success" {
            // Fill both sides of the /data slot range. Every volatile
            // payload must remain distinct through its last valid byte.
            precondition(fs.temporaryUsage == (0, 128, 131072))
            precondition(fs.dataUsage == (0, 96, 65536))
            // __realpathat preserves the selected hard link. funlinkat
            // compares the underlying inode, including through an alias.
            let pin = text(64, "/tmp/original"), alias = text(96, "/tmp/alias")
            precondition(call(5, pin, 0xa02, 0o600) == .value(3))
            precondition(call(9, pin, alias) == .value(0))
            precondition(fs.call(.init(x0: 0xffff_ff9c, x1: alias, x2: 512, x3: 1024,
                                        x4: 0, x5: 0, x8: 574)) == .value(0))
            precondition(UserSpace.text(512) == "/tmp/alias")
            precondition(call(568, 0xffff_ff9c, alias, 3) == .value(0))
            precondition(call(10, pin) == .value(0) && call(6, 3) == .value(0))
            for i in 0..<128 {
                precondition(call(5, text(64, "/tmp/t\(i)"), 0xa02, 0o600) == .value(3))
                precondition(call(478, 3, 131071) == .value(131071))
                UserSpace.memory[512] = UInt8(i)
                precondition(call(437, 3, 1) == .value(0))
                precondition(call(371, 3, 1, text(128, "tag")) == .value(0))
                precondition(call(437, 3, 1) == .value(4))
                precondition(call(4, 3, 512, 1) == .value(1))
                precondition(call(4, 3, 512, 1) == .error(27))
                precondition(call(6, 3) == .value(0))
            }
            precondition(call(136, text(64, "/tmp/extra"), 0o700) == .error(28))
            precondition(fs.temporaryUsage.used == 128 && fs.dataUsage.used == 0)
            precondition(VirtioBlock.operations.isEmpty)
        }
        #endif
        if name == "full" {
            for i in DataVolume.slots {
                precondition(call(136, text(64, "/data/d\(i)"), 0o700) == .value(0))
            }
            VirtioBlock.operations = []
            precondition(call(5, path, 0x202, 0o600) == .error(28))
            precondition(Filesystem.sync() && VirtioBlock.operations.isEmpty)
            return
        }
        fs.groups.effective = UInt64(UInt32.max)
        precondition(call(5, path, 0x202, 0o600) == .error(22) && VirtioBlock.operations.isEmpty)
        fs.groups.effective = 0
        precondition(call(5, path, 0x202, 0o600) == .value(3))
        precondition(call(192, 3, 59) == .value(0)) // Data v1 has no ACL records
        precondition(call(349, 3, 2, 1024) == .error(45))
        precondition(call(348, path, 2, 1024) == .error(45))
        // The v1 disk format has no extended attribute storage.
        precondition(call(371, 3, 1, text(128, "tag")) == .error(45))
        precondition(call(438, path, 1) == .error(45))
        precondition(call(4, 3, text(128, "old"), 3) == .value(3))
        precondition(call(478, 3, 0) == .value(0))
        let success = name == "success"
        VirtioBlock.operations = []
        VirtioBlock.failAt = success ? 0 : Int(name) ?? 5
        switch name {
        case "create": precondition(call(5, other, 0x202, 0o600) == .error(5))
        case "truncate": precondition(call(5, path, 0x402) == .error(5))
        case "rename": precondition(call(128, path, other) == .error(5))
        default:
            precondition(call(4, 3, text(128, "new"), 3) == (success ? .value(3) : .error(5)))
            // Zero represents a flush. Invalidate, publish payload and
            // directory, then publish a valid header in the inactive bank.
            let steps: [UInt64] = [16385, 0, 16482, 16386, 0, 16385, 0]
            precondition(VirtioBlock.operations == Array(steps.prefix(Int(name) ?? 7)))
        }
        precondition(Filesystem.sync() == success)
        precondition(Filesystem.dataFailed != success)
        precondition(call(95, 3) == (success ? .value(0) : .error(5)))
        precondition(call(33, path) == .value(0) && call(33, other) == .error(2))
        if success { precondition(call(478, 3, 0) == .value(0)) }
        let expected = Array((success ? "new" : "old").utf8)
        precondition(call(3, 3, 256, 8) == .value(3))
        precondition(Array(UserSpace.memory[256..<259]) == expected)
        if !success {
            precondition(call(4, 3, 128, 3) == .error(5)) // previously open handle
            precondition(call(5, path, 2) == .error(30)) // new write access
        }
        #if XFCE
        if success {
            precondition(call(480, 3, 65537) == .error(27))
            precondition(fs.dataUsage.used == 1)
            for i in 0..<128 {
                let name = text(64, "/tmp/t\(i)")
                precondition(call(5, name) == .value(4))
                precondition(call(478, 4, 131071) == .value(131071))
                precondition(call(3, 4, 512, 1) == .value(1) && UserSpace.memory[512] == UInt8(i))
                precondition(call(6, 4) == .value(0))
                precondition(call(10, name) == .value(0))
            }
            precondition(fs.temporaryUsage.used == 0)
        }
        #endif
        // Failed open must not leak fd 4. Other mounts must stay usable.
        precondition(call(5, text(64, "/tmp/file"), 0x202, 0o600) == .value(4))
        precondition(call(4, 4, 128, 3) == .value(3) && call(95, 4) == .value(0))
        precondition(call(6, 4) == .value(0))
        precondition(call(5, text(64, "/etc/motd")) == .value(4))
        precondition(call(3, 4, 256, 1) == .value(1))
        fs.onExit()

        // Check durable bytes through a new mount, independent of the
        // file table used by the syscalls above.
        VirtioBlock.checkSnapshot(updated: false)
        if success { VirtioBlock.checkSnapshot(updated: true) }
        var fresh = DataVolume()
        precondition(fresh.mount(&files, &payload))
        let i = DataVolume.slots.lowerBound
        precondition(files[i].name.bytes.span.extracting(0..<files[i].name.count).equals("file"))
        precondition(files[i].size == 3 && files[i + 1].name.count == 0)
        for j in 0..<3 { precondition(payload[i * 65536 + j] == expected[j]) }
    }
}
#endif
