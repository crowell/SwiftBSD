import Synchronization

enum ResultCode: Equatable { case value(UInt64), error(UInt64) }

enum UserSpace {
    private static let memory = Mutex([UInt8]())
    static var bytes: [UInt8] { memory.withLock { $0 } }
    static func read<T>(_ address: UInt64, _ n: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        let data = bytes
        guard address == 1, n == data.count else { return nil }
        return body(data.span)
    }
    static func write(_ address: UInt64, _ n: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard address == 1, n <= 1024 else { return false }
        var data = [UInt8](repeating: 255, count: Int(n))
        var output = data.mutableSpan
        body(&output)
        memory.withLock { $0 = data }
        return true
    }
}

@main
struct SystemMouseTests {
    static func main() {
        var mouse = SystemMouse()
        mouse.update(.max, .min, true)
        mouse.update(512, 384, false)
        precondition(mouse.count == 0 && mouse.read(1, 8) == .error(35))
        mouse.update(509, 389, true)
        mouse.update(509, 389, false)
        precondition(mouse.read(1, 4) == .value(0))
        precondition(mouse.read(0, 10) == .error(14) && mouse.count == 2)
        precondition(mouse.read(1, 9) == .value(5))
        precondition(UserSpace.bytes == [0x83, 254, 253, 255, 254])
        precondition(mouse.ioctl(0x8004_4d05, 0) == .error(14))
        precondition(UserSpace.write(1, 4) { for i in 0..<4 { $0[i] = i == 0 ? 2 : 0 } })
        precondition(mouse.ioctl(0x8004_4d05, 1) == .error(22))
        precondition(UserSpace.write(1, 4) { for i in 0..<4 { $0[i] = i == 0 ? 1 : 0 } })
        precondition(mouse.ioctl(0x8004_4d05, 1) == .value(0))
        precondition(mouse.ioctl(0x4004_4d04, 1) == .value(0))
        precondition(UserSpace.bytes == [1, 0, 0, 0])
        precondition(mouse.ioctl(0x401c_4d02, 1) == .value(0))
        let mode = UserSpace.bytes
        precondition(mode.count == 28 && mode[0] == 12 && mode[16] == 1 && mode[20] == 8)
        precondition(mode.suffix(4) == [0xf8, 0x80, 0, 0])
        precondition(mouse.read(1, 8) == .value(8))
        precondition(UserSpace.bytes == [0x87, 0, 0, 0, 0, 0, 0, 127])
        mouse.update(0, 767, false)
        mouse.update(1023, 0, true)
        precondition(mouse.read(1, 1024) == .value(64))
        var x = 509, y = 389
        let packets = UserSpace.bytes
        for i in stride(from: 0, to: packets.count, by: 8) {
            x += Int(Int8(bitPattern: packets[i + 1])) + Int(Int8(bitPattern: packets[i + 3]))
            y -= Int(Int8(bitPattern: packets[i + 2])) + Int(Int8(bitPattern: packets[i + 4]))
        }
        precondition(x == 1023 && y == 0 && mouse.count == 0)
        for i in 0..<500 { mouse.update(0, 0, i & 1 == 0) }
        precondition(mouse.count == 128 && mouse.read(1, 1024) == .value(1024))
        precondition(UserSpace.bytes[1016] == 0x87)
        var ps2 = SystemMouse()
        // Ignore unsynchronized bytes, then translate deltas, all three
        // buttons and releases without clamping to the old 1024x768 grid.
        for byte: UInt8 in [0, 7, 0x19, 253, 5, 0x0a, 0, 0, 0x0c, 0, 0, 8, 0, 0] {
            ps2.ps2(byte)
        }
        precondition(ps2.read(1, 20) == .value(20))
        precondition(UserSpace.bytes == [0x83, 254, 2, 255, 3, 0x86, 0, 0, 0, 0,
                                         0x85, 0, 0, 0, 0, 0x87, 0, 0, 0, 0])
        for byte: UInt8 in [0xc8, 255, 255, 0x28, 255, 0] { ps2.ps2(byte) }
        precondition(ps2.read(1, 15) == .value(10))
        precondition(UserSpace.bytes == [0x87, 120, 136, 120, 136, 0x87, 7, 248, 8, 248])
        print("FreeBSD sysmouse packets, PS/2 input, protocol levels, faults and overflow passed")
    }
}
