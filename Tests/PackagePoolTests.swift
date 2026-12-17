// The real desktop disk driver runs against the same simulated virtio
// transport as v2. Materialize only the prefix this fixture accesses.
import Foundation

extension Array where Element == TemporaryFile {
    init(repeating file: TemporaryFile) { self.init(repeating: file, count: DataVolume.fileCount) }
}

final class PackagePayload {
    private var data = [UInt8](repeating: 0xe5, count: 40 << 20)

    static func offset(_ index: Int) -> Int {
        if DataVolume.extents.contains(index) { return DataVolume.offset(index) }
        return (index < 32 ? index : index - DataVolume.slots.count) << 17
    }
    subscript(_ i: Int) -> UInt8 {
        get { data[i] }
        set { data[i] = newValue }
    }
    func withBytes<T>(_ range: Range<Int>, _ body: (Span<UInt8>) -> T) -> T {
        let contents = data
        return body(contents.span.extracting(range))
    }
    func store(_ source: Span<UInt8>, at offset: Int) {
        for i in 0..<source.count { data[offset + i] = source[i] }
    }
    func clear(_ range: Range<Int>) {
        for i in range { data[i] = 0 }
    }
    func move(_ source: Int, to destination: Int, size: Int) {
        if size == 0 { return }
        let src = Self.offset(DataVolume.fileCount + source)
        let dst = Self.offset(DataVolume.fileCount + destination)
        data.replaceSubrange(dst..<(dst + size), with: data[src..<(src + size)])
    }
}

@main
struct PackagePoolTests {
    static func main() throws {
        let path = URL(fileURLWithPath: CommandLine.arguments[1])
        VirtioBlock.fixture = try Data(contentsOf: path, options: .alwaysMapped)
        precondition(Filesystem.mountData())
        var fs = Filesystem()
        let name = Array("/data/datafile".utf8) + [0]
        UserSpace.memory.replaceSubrange(1...name.count, with: name)
        func call(_ nr: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) -> ResultCode? {
            fs.call(UserFrame(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: nr))
        }
        let size: UInt64 = (17 << 20) + 1
        precondition(call(5, 1, 0x202, 0o600) == .value(3))
        precondition(call(480, 3, size) == .value(0))
        precondition(call(480, 3, UInt64(DataVolume.capacity) + 1) == .error(27))
        let index = fs.packageFile(3)!.index
        precondition(index == DataVolume.fileCount)
        UserSpace.pinned = index + 17
        precondition(call(480, 3, 1) == .error(16))
        UserSpace.pinned = nil
        UserSpace.memory[64] = 81
        precondition(call(476, 3, 64, 1, size - 1) == .value(1))
        precondition(call(95, 3) == .value(0))
        precondition(call(476, 3, 64, 1, 0) == .value(1))
        precondition(call(95, 3) == .value(0))

        // Overwrite one byte. Only its 64 KiB block and metadata need
        // updating, even when several MiB of the same file are live.
        VirtioBlock.transferred = 0
        UserSpace.memory[64] = 73
        precondition(call(476, 3, 64, 1, 0) == .value(1))
        precondition(call(95, 3) == .value(0))
        precondition(VirtioBlock.transferred == 65536 + 6 * 512)
        var files = DataVolume.Files(repeating: TemporaryFile())
        var bytes = PackagePayload()
        var disk = DataVolume()
        let base = DataVolume.offset(index)
        precondition(disk.mount(&files, &bytes))
        precondition(files[35].size == size && bytes[base] == 73 && bytes[base + 1] == 0)
        precondition(bytes[base + Int(size) - 1] == 81)
        // Corruption of the newest payload must restore the older copy.
        let block: UInt64 = DataVolume.sectors / 2 + 2 + UInt64(DataVolume.records)
        VirtioBlock.writes[block]![0] ^= 1
        disk = DataVolume()
        precondition(disk.mount(&files, &bytes) && bytes[base] == 81)
        // High-numbered writable entries must not reuse the inode
        // numbers of /usr/local directories on the same device.
        for i in 36...512 {
            let path = Array("/data/f\(i)".utf8) + [0]
            UserSpace.memory.replaceSubrange(1...path.count, with: path)
            precondition(call(5, 1, 0x202, 0o600) == .value(4))
            if i == 512 {
                precondition(call(551, 4, 512) == .value(0))
                let memory = UserSpace.memory
                precondition(memory.span.littleWord(at: 520) > UInt32.max)
            }
            precondition(call(6, 4) == .value(0))
        }
        // f56 and f257 collide in the disk name index. Exercise removal
        // from the middle of a chain, replacement, cross-parent moves,
        // slot reuse, and a still-open descriptor on the replaced inode.
        func guestPath(_ name: String, _ at: Int = 1) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(at..<(at + bytes.count), with: bytes)
            return UInt64(at)
        }
        precondition(call(10, guestPath("/data/f56")) == .value(0))
        precondition(call(33, guestPath("/data/f56")) == .error(2))
        precondition(call(5, guestPath("/data/f257")) == .value(4))
        precondition(call(5, guestPath("/data/f56"), 0x202, 0o600) == .value(5))
        precondition(call(4, 5, 64, 1) == .value(1))
        precondition(call(128, guestPath("/data/f56"), guestPath("/data/f257", 128)) == .value(0))
        precondition(call(3, 4, 66, 1) == .value(0))
        precondition(call(33, guestPath("/data/f56")) == .error(2))
        precondition(call(128, guestPath("/data/f257"), guestPath("/data/cache/f257", 128)) == .value(0))
        precondition(call(33, guestPath("/data/f257")) == .error(2))
        precondition(call(5, guestPath("/data/cache/f257")) == .value(6))
        precondition(call(3, 6, 66, 1) == .value(1) && UserSpace.memory[66] == 73)
        for fd: UInt64 in 4...6 { precondition(call(6, fd) == .value(0)) }
        // Hard links are directory names for a single inode. Losing its
        // first name must not release a live file or serialize a dead ID.
        let a = guestPath("/data/f50")
        let b = guestPath("/data/hard-a", 128)
        let c = guestPath("/data/hard-b", 256)
        precondition(call(5, a, 2) == .value(4))
        precondition(call(4, 4, 64, 1) == .value(1))
        precondition(call(9, a, b) == .value(0))
        precondition(call(9, b, c) == .value(0))
        precondition(call(10, a) == .value(0))
        precondition(call(95, 4) == .value(0))
        disk = DataVolume()
        precondition(disk.mount(&files, &bytes))
        precondition(files[50].aliases == 1 && files[50].size == 1)
        precondition(files[50].name.count == 6)
        precondition(files[513].linked == 50 || files[514].linked == 50)
        precondition(call(10, b) == .value(0))
        precondition(call(128, c, a) == .value(0))
        precondition(call(6, 4) == .value(0))
        // Fill the free slot left by replacement, then reach the last
        // disk slot. An unlinked descriptor keeps its slot until close.
        for i in 512..<(32 + DataVolume.records) {
            let name = guestPath("/data/full\(i)")
            precondition(call(5, name, 0x202, 0o600) == .value(4))
            precondition(call(6, 4) == .value(0))
        }
        let extra = guestPath("/data/extra", 128)
        precondition(call(5, extra, 0x202, 0o600) == .error(28))
        let old = guestPath("/data/f36")
        precondition(call(5, old) == .value(4))
        precondition(call(10, old) == .value(0))
        precondition(call(5, extra, 0x202, 0o600) == .error(28))
        precondition(call(6, 4) == .value(0))
        precondition(call(5, extra, 0x202, 0o600) == .value(4))
        precondition(call(33, old) == .error(2) && call(6, 4) == .value(0))
        print("Desktop shared storage, directory index, dirty block and rollback tests passed")
    }
}
