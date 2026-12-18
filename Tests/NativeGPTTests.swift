import Foundation

@main struct NativeGPTTests {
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
        precondition(disk.zfs == (args[2] == "zfs"))
        precondition(disk.start > 34 && disk.sectors > 0 && disk.packageSectors == UInt64(args[3]))
        precondition(disk.packageSectors == 0 || disk.start + disk.sectors <= disk.packages)
        precondition(NativeGPT(primary.span, capacity: capacity + 1, backup: false) == nil)
        precondition(NativeGPT(backup.span, capacity: capacity, backup: false) == nil)
        precondition(NativeGPT(primary.span.extracting(0..<512), capacity: capacity, backup: false) == nil)
    }
}
