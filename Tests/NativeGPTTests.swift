import Foundation

@main struct NativeGPTTests {
    // Mirrors Arch/uefi/native.h. A mismatched boot endpoint must never
    // authorize a write, even when two disks have the same dimensions.
    static func endpoints(_ disk: NativeGPT) {
        var path = [UInt8](repeating: 0, count: 128)
        func put(_ start: Int, _ word: UInt64) {
            for i in 0..<8 { path[start + i] = UInt8(truncatingIfNeeded: word >> (i * 8)) }
        }
        path[1] = 0x28
        path[2] = 1
        put(24, 0x0000_0002_002a_0104)
        put(32, disk.start)
        put(40, disk.sectors)
        put(48, disk.rootIDLow)
        put(56, disk.rootIDHigh)
        path[64] = 2
        path[65] = 2
        precondition(IntelDiskPath(path.span)?.transport == .virtio)
        precondition(IntelDiskPath(path.span.extracting(0..<127)) == nil)
        path[1] = 0xfa
        precondition(IntelDiskPath(path.span) == nil)
        put(8, 0xffff_0001_000a_1203)
        put(72, 0x2b8a)
        put(86, 0xfebf_f000)
        put(110, 1024)
        put(86, 0x7fff_f000)
        precondition(IntelDiskPath(path.span) == nil)
        put(86, 0x8000_0000)
        let sata = IntelDiskPath(path.span)!
        precondition(sata.transport == .ahci && sata.unit == 1 && sata.matches(disk))
        for i in [2, 8, 9, 10, 13, 14, 16, 24, 28, 64, 65, 72, 75, 86, 102, 110] {
            path[i] ^= 1
            precondition(IntelDiskPath(path.span) == nil)
            path[i] ^= 1
        }
        for i in [32, 40, 48, 56] {
            path[i] ^= 1
            precondition(IntelDiskPath(path.span)?.matches(disk) != true)
            path[i] ^= 1
        }
        put(8, 0x0000_0001_0010_1703)
        precondition(IntelDiskPath(path.span) == nil) // BAR too short for doorbells
        put(86, 0x10_0000_0000)
        put(110, 16384)
        path[0] = 3
        path[1] = 0
        let nvme = IntelDiskPath(path.span)!
        precondition(nvme.selector == 0x8003_0000 && nvme.transport == .nvme &&
                     nvme.unit == 1 && nvme.matches(disk))
        for address: UInt64 in [0, 0x1540_0000, 0x1_0000_0000, 0x1_8000_0000, .max] {
            put(86, address)
            precondition(IntelDiskPath(path.span) == nil)
        }
        put(86, 0x10_0000_0000)
        put(8, 0x0000_0000_0010_1703)
        precondition(IntelDiskPath(path.span) == nil)
    }

    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 4)
        let file = try FileHandle(forReadingFrom: URL(fileURLWithPath: args[1]))
        defer { try? file.close() }
        let capacity = try file.seekToEnd() / 512
        try file.seek(toOffset: 512)
        let primary = [UInt8](file.readData(ofLength: NativeGPT.length))
        try file.seek(toOffset: (capacity - 33) * 512)
        let backup = [UInt8](file.readData(ofLength: NativeGPT.length))
        let first = NativeGPT(primary.span, capacity: capacity, backup: false)
        let last = NativeGPT(backup.span, capacity: capacity, backup: true)
        if args[2] == "reject" {
            precondition(first == nil || first != last)
            return
        }
        guard let disk = first, disk == last else { fatalError("GPT rejected") }
        endpoints(disk)
        precondition(disk.zfs == (args[2] == "zfs"))
        precondition(disk.start > 34 && disk.sectors > 0 && disk.packageSectors == UInt64(args[3]))
        precondition(disk.packageSectors == 0 || disk.start + disk.sectors <= disk.packages)
        precondition(NativeGPT(primary.span, capacity: capacity + 1, backup: false) == nil)
        precondition(NativeGPT(backup.span, capacity: capacity, backup: false) == nil)
        precondition(NativeGPT(primary.span.extracting(0..<512), capacity: capacity, backup: false) == nil)
    }
}
