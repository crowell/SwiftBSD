// Host substitutes for guest memory and the 64 KiB Virtio DMA transport.
// Inputs are read-only fixtures. All simulated disk writes live in RAM.
import Foundation

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[offset + i]) << (8 * i) }
        return value
    }

    func equals(_ string: String) -> Bool {
        let text = string.utf8Span.span
        guard count == text.count else { return false }
        for i in 0..<count where self[i] != text[i] { return false }
        return true
    }
}

extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

struct FilePermissions {
    var uid: UInt64 = 0, gid: UInt64 = 0, mode: UInt64 = 0o600
}

struct FileTime {
    var seconds: UInt64 = 0, nanos: UInt64 = 0
}

struct FileTimes {
    var access = FileTime(), modified = FileTime(), changed = FileTime(), birth = FileTime()
}

struct TemporaryFile {
    var times = FileTimes()
    struct Name {
        var bytes = InlineArray<255, UInt8>(repeating: 0)
        var count = 0
        init() {}
        init(_ name: Span<UInt8>) {
            count = name.count
            for i in 0..<count { bytes[i] = name[i] }
        }
    }
    var name = Name()
    var attributes = FilePermissions()
    var parent = -4, size = 0
    var isDirectory = false, isSymlink = false
}

struct PackagePayload {
    private var data = [UInt8](repeating: 0xe5, count: 130 << 20)
    subscript(_ i: Int) -> UInt8 {
        get { data[i] }
        set { data[i] = newValue }
    }
    func withBytes<T>(_ range: Range<Int>, _ body: (Span<UInt8>) -> T) -> T {
        body(data.span.extracting(range))
    }
}

enum VirtioBlock {
    static var fixture = Data()
    static var sectors: UInt64 { UInt64(fixture.count / 512) }
    static var transferred = 0
    static var writes = [UInt64: [UInt8]]()
    static func start() -> Bool { true }
    static func flush() -> Bool { true }

    static func read(_ sector: UInt64, into data: inout MutableSpan<UInt8>) -> Bool {
        precondition(data.count > 0 && data.count <= 65536 && data.count % 512 == 0)
        if let block = writes[sector] {
            precondition(data.count == block.count)
            for i in 0..<data.count { data[i] = block[i] }
        } else {
            for i in 0..<data.count { data[i] = fixture[Int(sector) * 512 + i] }
        }
        return true
    }

    static func write(_ sector: UInt64, from data: Span<UInt8>) -> Bool {
        precondition(data.count > 0 && data.count <= 65536 && data.count % 512 == 0)
        precondition(sector > 0 && sector + UInt64(data.count / 512) <= sectors)
        transferred += data.count
        writes[sector] = (0..<data.count).map { data[$0] }
        return true
    }
}

@main
struct PackageDiskTests {
    static func main() throws {
        var disk = DataVolume()
        var files = DataVolume.Files(repeating: TemporaryFile())
        var bytes = PackagePayload()
        let args = CommandLine.arguments
        func load(_ path: String) throws {
            VirtioBlock.fixture = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        }
        try load(args[1])
        precondition(!disk.mount(&files, &bytes) && VirtioBlock.writes.isEmpty)
        try load(args[2])
        precondition(disk.mount(&files, &bytes))
        let dirs = ["bin", "lib", "libexec", "share", "man", "include", "pkgdb", "cache"]
        for (i, name) in dirs.enumerated() {
            let f = files[32 + i]
            precondition(f.name.bytes.span.extracting(0..<f.name.count).equals(name))
            precondition(f.isDirectory && !f.isSymlink && f.parent == (i < 6 ? 41 : -4) && f.attributes.mode == 0o755)
        }

        let file = DataVolume.offset(159), link = DataVolume.offset(50)
        precondition(DataVolume.offset(32) == 2 << 20 && file == 129 << 20)
        let size = 1 << 20
        files[159].name = TemporaryFile.Name("target".utf8Span.span)
        files[159].parent = 33
        files[159].size = size
        files[159].times.modified = FileTime(seconds: 71, nanos: 999999999)
        for i in 0..<size { bytes[file + i] = UInt8(truncatingIfNeeded: i + i / 65536) }
        files[50].name = TemporaryFile.Name("alias".utf8Span.span)
        files[50].parent = 32
        files[50].isSymlink = true
        let target = "../lib/target"
        files[50].size = target.utf8.count
        for (i, byte) in target.utf8.enumerated() { bytes[link + i] = byte }
        disk.changed(50)
        disk.changed(159)
        precondition(disk.commit(files, bytes) && !disk.dirty)
        let linkSector: UInt64 = 327681 + 129 + 18 * 2048
        precondition(VirtioBlock.writes[linkSector]![target.utf8.count...].allSatisfy { $0 == 0 })

        // Warm both disjoint banks. The third commit must leave the
        // untouched MiB slot alone while changing a different inode.
        disk.changed(50)
        precondition(disk.commit(files, bytes))
        VirtioBlock.transferred = 0
        disk.changed(50)
        precondition(disk.commit(files, bytes))
        precondition(VirtioBlock.transferred == 65536 + 3 * 512)
        // Same-size data changes invalidate BOTH banks. Verify both by
        // inspecting the actual writes, then restore the test pattern.
        for value: UInt8 in [77, 0] {
            bytes[file] = value
            disk.changed(159)
            precondition(disk.commit(files, bytes))
            disk.changed(50)
            precondition(disk.commit(files, bytes))
            for bank in [UInt64(1), 327681] {
                precondition(VirtioBlock.writes[bank + 129 + 127 * 2048]![0] == value)
            }
        }
        bytes[file + size - 1] = 0
        bytes[link] = 0
        disk = DataVolume()
        precondition(disk.mount(&files, &bytes))
        precondition(files[159].times.modified.seconds == 71 && files[159].times.modified.nanos == 999999999)
        precondition(files[159].size == size && files[159].parent == 33)
        for i in 0..<size { precondition(bytes[file + i] == UInt8(truncatingIfNeeded: i + i / 65536)) }
        precondition(files[50].isSymlink && !files[50].isDirectory && files[50].parent == 32)
        precondition(bytes.withBytes(link..<(link + files[50].size)) { $0.equals(target) })
        disk.changed(50)
        disk.changed(159)
        bytes[link] = 0
        precondition(!disk.commit(files, bytes))
        bytes[link] = 46
        files[50].size = 1024
        precondition(!disk.commit(files, bytes))

        // Shrink across a DMA boundary and remove the link, then damage
        // the new generation's final chunk and recover both previous entries.
        files[50] = TemporaryFile()
        files[159].size = 65539
        precondition(disk.commit(files, bytes))
        let tail: UInt64 = 1 + 129 + 127 * 2048 + 128
        precondition(VirtioBlock.writes[tail]![3...].allSatisfy { $0 == 0 })
        disk = DataVolume()
        precondition(disk.mount(&files, &bytes))
        precondition(files[50].name.count == 0 && !files[50].isSymlink && files[159].size == 65539)
        VirtioBlock.writes[tail]![2] ^= 1
        disk = DataVolume()
        precondition(disk.mount(&files, &bytes))
        precondition(files[159].times.modified.seconds == 71 && files[159].times.modified.nanos == 999999999)
        precondition(files[159].size == size && files[50].isSymlink)
        precondition(bytes[file + 65538] == 3 && bytes[(2 << 20) - 1] == 0xe5)
        print("Package volume snapshot tests passed")
    }
}
