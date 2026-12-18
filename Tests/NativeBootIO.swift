// Host-side measurement of the same manifest walk used before ExitBootServices.
// The output file and byte counts exclude metadata and duplicate hard links.
// Reads include every 512-byte sector requested of the root partition.
import Foundation

enum Platform {
    static let machine: UInt16 = CommandLine.arguments[1] == "arm64" ? 183 : 62
    static func withBase<T>(_ body: (Span<UInt8>) -> T) -> T {
        fatalError("no previously mounted image during firmware boot")
    }
}

private enum Failure: Error { case arguments, invalidImage, invalidManifest, load(UInt64) }

private final class Partition: UFSBlockDevice {
    let file: FileHandle
    let layout: NativeGPT
    var sectors: UInt64 { layout.sectors }
    var calls = 0
    var bytes: UInt64 = 0

    init(_ path: String) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else { throw Failure.invalidImage }
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        let length = try input.seekToEnd()
        guard length >= 1024 * 512, length % 512 == 0 else { throw Failure.invalidImage }
        let capacity = length / 512
        func table(_ position: UInt64, backup: Bool) throws -> NativeGPT? {
            try input.seek(toOffset: position * 512)
            let bytes = [UInt8](input.readData(ofLength: NativeGPT.length))
            return NativeGPT(bytes.span, capacity: capacity, backup: backup)
        }
        guard let primary = try table(1, backup: false),
              try table(capacity - 33, backup: true) == primary else { throw Failure.invalidImage }
        file = input
        layout = primary
    }

    func read(_ sector: UInt64, into output: inout MutableSpan<UInt8>) -> Bool {
        guard sector < sectors, output.count > 0, output.count <= 131072, output.count % 512 == 0,
              UInt64(output.count / 512) <= sectors - sector else { return false }
        do {
            try file.seek(toOffset: (layout.start + sector) * 512)
            let data = [UInt8](try file.read(upToCount: output.count) ?? Data())
            guard data.count == output.count else { return false }
            for i in 0..<output.count { output[i] = data[i] }
            calls += 1
            bytes += UInt64(output.count)
            return true
        } catch { return false }
    }
}

@main struct NativeBootIO {
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4, ["arm64", "amd64"].contains(args[1]) else {
            print("usage: native-boot-io arm64|amd64 installed.raw manifest.bin")
            throw Failure.arguments
        }
        let disk = try Partition(args[2])
        defer { try? disk.file.close() }
        let manifest = [UInt8](try Data(contentsOf: URL(fileURLWithPath: args[3])))
        let size = BaseImage.nativeSize(manifest.span)
        guard size >= 24, size < 1 << 30 else { throw Failure.invalidManifest }
        var image = [UInt8](repeating: 0, count: size)
        var target = image.mutableSpan
        var files = 0, bytes = 0
        let result: UInt64
        let start = ContinuousClock.now
        let bootPath = "/boot/swiftbsd-local"
        let local = bootPath.utf8Span.span
        if disk.layout.zfs {
            guard var pool = ZFS.open(sectors: disk.sectors, read: disk.read) else { throw Failure.invalidImage }
            let directory = pool.info(local, read: disk.read)
            if let directory, !directory.directory { throw Failure.invalidImage }
            result = BaseImage.populate(manifest.span, &target, separateLocal: directory != nil) { path, output in
                files += 1
                bytes += output.count
                return pool.readExact(path, into: &output, read: disk.read)
            }
        } else {
            guard let fs = UFS2(disk) else { throw Failure.invalidImage }
            let directory = fs.lookup(local, follow: false)
            if let directory, !directory.directory { throw Failure.invalidImage }
            var reader = UFS2.BootReader(fs)
            result = BaseImage.populate(manifest.span, &target, separateLocal: directory != nil) { path, output in
                files += 1
                bytes += output.count
                return reader.readExact(path, into: &output)
            }
        }
        guard result == 0, files > 0 else { throw Failure.load(result) }
        let elapsed = start.duration(to: .now)
        print(args[1], disk.layout.zfs ? "zfs" : "ufs", "files", files, "payload_bytes", bytes,
              "read_requests", disk.calls, "read_bytes", disk.bytes, "host_time", elapsed)
    }
}
