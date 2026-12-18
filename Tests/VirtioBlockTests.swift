// Feed the real block driver a sparse in-memory device. Each invocation
// starts with a fresh driver, as a guest boot would.
import Foundation

enum Console {
    static func write(_ value: StaticString) {}
    static func hex(_ value: UInt64) {}
}
func virtio_pause() { preconditionFailure("Unexpected stalled device") }

enum VirtioDMA {
    static let storage: UInt64 = 0
    static var memory = [UInt8](repeating: 0, count: 4 * 65536)
    static func withBytes(_ address: UInt64, _ count: Int,
                          _ body: (inout MutableSpan<UInt8>) -> Void) {
        // Paired reads access two disjoint buffers at once.
        let range = Int(address)..<(Int(address) + count)
        var data = Array(memory[range])
        var bytes = data.mutableSpan
        body(&bytes)
        memory.replaceSubrange(range, with: data)
    }
}

struct VirtioDevice {
    enum Kind { case block }
    static var size: UInt64 = 0
    static var serial = ""
    static var sectors = [UInt64: [UInt8]]()
    static var reads = [UInt64]()
    static var writes = [UInt64]()
    static var identified = false
    let features: UInt32 = 0x200
    func configByte(_ i: UInt32) -> UInt8 { UInt8(truncatingIfNeeded: Self.size >> (i * 8)) }
    func open(kind: Kind, supported: UInt32, required: UInt32) -> Bool { true }
    func start() -> Bool { true }
    func stop() {}
}

struct VirtQueue {
    let count: UInt16 = 8
    let failed = false
    var done = [(id: UInt16, length: UInt32)]()
    func setup(_ device: VirtioDevice, index: UInt16, dma: UInt64) -> Bool { true }
    func notify(_ device: VirtioDevice) {}
    mutating func pop() -> (id: UInt16, length: UInt32)? { done.popLast() }

    mutating func request(header: UInt64, data: UInt64, length: UInt32,
                          writable: Bool, paired: Bool) -> Bool {
        let command = VirtioDMA.memory.span.littleWord(at: Int(header))
        let sector = VirtioDMA.memory.span.littleWord(at: Int(header) + 8)
        precondition(sector < VirtioDevice.size && UInt64(length / 512) <= VirtioDevice.size - sector)
        if command == 4 {
            precondition(sector == 0 && length == 0)
        } else {
            VirtioDMA.withBytes(data, Int(length)) { buffer in
                switch command {
                case 0:
                    VirtioDevice.reads.append(sector)
                    for i in 0..<buffer.count {
                        let source = sector + UInt64(i / 512)
                        buffer[i] = VirtioDevice.sectors[source]?[i % 512] ?? UInt8(truncatingIfNeeded: source)
                    }
                case 1:
                    VirtioDevice.writes.append(sector)
                    precondition(buffer[0] == 1)
                case 8:
                    VirtioDevice.identified = true
                    for (i, byte) in VirtioDevice.serial.utf8.enumerated() { buffer[i] = byte }
                default:
                    preconditionFailure("Unexpected block request")
                }
            }
        }
        VirtioDMA.memory[Int(header) + 16] = 0
        done.append((paired ? 3 : 0, writable ? length + 1 : 1))
        return true
    }
}

@main
struct VirtioBlockTests {
    static func main() throws {
        let args = CommandLine.arguments
        let prefix = try Data(contentsOf: URL(fileURLWithPath: args[1]))
        VirtioDevice.size = UInt64(args[2])!
        VirtioDevice.serial = args[3]
        let first = UInt64(args[4])!, length = UInt64(args[5])!
        for i in 0..<34 {
            VirtioDevice.sectors[UInt64(i)] = Array(prefix[(512 * i)..<(512 * (i + 1))])
        }
        if first != 0 { VirtioDevice.sectors[first] = Array(prefix.suffix(512)) }
        var data = [UInt8](repeating: 1, count: 512)
        var bytes = data.mutableSpan
        precondition(VirtioBlock.start() == (length != 0))
        precondition(VirtioBlock.sectors == length)
        if length == 0 {
            precondition(!VirtioBlock.write(1, from: bytes.span) && VirtioDevice.writes.isEmpty)
            precondition(!VirtioBlock.flush())
            return
        }
        precondition(VirtioDevice.identified == (first == 0))
        precondition(!VirtioBlock.read(length, into: &bytes))
        precondition(!VirtioBlock.write(.max, from: bytes.span))
        precondition(!VirtioBlock.write(0, from: bytes.span))
        precondition(!VirtioBlock.write(length, from: bytes.span))
        precondition(VirtioBlock.readAndMirror(1, comparing: length, into: &bytes) == false)
        precondition(VirtioDevice.writes.isEmpty)
        precondition(VirtioBlock.read(0, into: &bytes) && bytes[0] == 0x53)
        precondition(VirtioDevice.reads.last == first)
        precondition(VirtioBlock.readAndMirror(257, comparing: length - 1, into: &bytes) == true)
        precondition(VirtioDevice.reads.suffix(2) == [first + 257, first + length - 1])
        precondition(VirtioDevice.writes == [first + length - 1] && VirtioBlock.flush())
    }
}
