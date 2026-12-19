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
    static func testUSB() {
        var keys = USBKeyboard()
        var events = [Int]()
        func send(_ data: [UInt8]) -> Bool {
            keys.receive(data.span) { events.append($1 ? $0 : -$0) }
        }
        // Simultaneous Ctrl-Alt-T, rollover, duplicate, reorder, release.
        precondition(send([5, 0, 23, 0, 0, 0, 0, 0]))
        precondition(events == [29, 56, 20])
        precondition(!send([0, 0, 1, 1, 1, 1, 1, 1]))
        precondition(!send([0, 0, 4]) && !send([0, 1, 0, 0, 0, 0, 0, 0]))
        precondition(send([5, 0, 0, 23, 23, 0, 0, 0]))
        precondition(events == [29, 56, 20])
        precondition(send([2, 0, 4, 82, 0, 0, 0, 0]))
        precondition(send([2, 0, 82, 4, 0, 0, 0, 0]))
        precondition(events == [29, 56, 20, -20, -29, -56, 42, 30, 103])
        events.removeAll()
        precondition(send([0, 0, 0, 0, 0, 0, 0, 0]))
        precondition(events == [-103, -30, -42])

        func pointer(_ data: [UInt8], absolute: Bool) -> USBPointer? {
            USBPointer(data.span, absolute: absolute)
        }
        var mouse = SystemMouse()
        precondition(pointer([1, 2], absolute: false) == nil)
        precondition(pointer([1, 0, 128, 0, 0, 0], absolute: true) == nil)
        precondition(pointer([1, 0, 0, 255, 255], absolute: true) == nil)
        precondition(UserSpace.write(1, 4) { for i in 0..<4 { $0[i] = i == 0 ? 1 : 0 } })
        precondition(mouse.ioctl(0x8004_4d05, 1) == .value(0))
        // Relative three/four-byte HID mice. Check Y, wheel direction,
        // right click, middle click and release in level 1 SysMouse.
        for event: [UInt8] in [[2, 253, 5, 1], [4, 0, 0, 255], [0, 0, 0]] {
            mouse.usb(pointer(event, absolute: false)!, width: 1280, height: 800)
        }
        precondition(mouse.read(1, 24) == .value(24))
        precondition(UserSpace.bytes == [0x86, 254, 253, 255, 254, 127, 0, 127,
                                         0x85, 0, 0, 0, 0, 0, 1, 127,
                                         0x87, 0, 0, 0, 0, 0, 0, 127])
        // The first tablet event at screen center undoes the preceding
        // relative (-3, +5) movement, then advances to the tablet target.
        for event: [UInt8] in [[0, 0, 64, 0, 64], [1, 0, 96, 0, 32, 0], [1, 0, 96, 0, 32]] {
            mouse.usb(pointer(event, absolute: true)!, width: 1280, height: 800)
        }
        precondition(mouse.read(1, 24) == .value(24))
        precondition(UserSpace.bytes == [0x87, 1, 2, 2, 3, 0, 0, 127,
                                         0x87, 120, 100, 120, 100, 0, 0, 127,
                                         0x83, 40, 0, 40, 0, 0, 0, 127])
    }

    static func testTabletClickTarget() {
        var mouse = SystemMouse()
        precondition(UserSpace.write(1, 4) { for i in 0..<4 { $0[i] = i == 0 ? 1 : 0 } })
        precondition(mouse.ioctl(0x8004_4d05, 1) == .value(0))
        // UTM can deliver one report for a jump from screen center to
        // Applications and a click, then another for drag and release.
        func tablet(_ bytes: [UInt8]) {
            mouse.usb(USBPointer(bytes.span, absolute: true)!, width: 1024, height: 768)
        }
        tablet([1, 0, 5, 43, 2, 0]) // (40,13)
        tablet([0, 0, 64, 0, 64, 1]) // (512,384), wheel up
        precondition(mouse.read(1, 32) == .value(32))
        let packets = UserSpace.bytes
        var x = 512, y = 384
        for i in stride(from: 0, to: packets.count, by: 8) {
            func signed(_ j: Int) -> Int { Int(Int8(bitPattern: packets[i + j])) }
            x += signed(1) + signed(3)
            y -= signed(2) + signed(4)
            let down = packets[i] & 4 == 0
            precondition(down == (i == 8 || i == 16))
            precondition(packets[i + 5] == (i == 24 ? 127 : 0))
            if i == 8 { precondition(x == 40 && y == 13) }
        }
        precondition(x == 512 && y == 384 && mouse.count == 0)
    }

    static func testPointerSwitching() {
        var mouse = SystemMouse()
        // Use a small display so a single relative report can cross an edge.
        func usb(_ bytes: [UInt8], absolute: Bool) {
            mouse.usb(USBPointer(bytes.span, absolute: absolute)!, width: 128, height: 64)
        }
        func tablet(_ x: UInt8, _ y: UInt8) {
            usb([0, 0, x, 0, 2 * y], absolute: true)
        }
        func expectMove(_ dx: Int, _ dy: Int) {
            precondition(mouse.read(1, 5) == .value(5))
            let packet = UserSpace.bytes
            func signed(_ index: Int) -> Int { Int(Int8(bitPattern: packet[index])) }
            precondition(signed(1) + signed(3) == dx && signed(2) + signed(4) == dy)
        }
        // First PS/2 motion can precede any tablet report.
        mouse.setScreen(width: 128, height: 64)
        for byte: UInt8 in [8, 10, 6] { mouse.ps2(byte) }
        expectMove(10, 6)
        tablet(64, 32)
        expectMove(-10, -6)

        // UTM captures the pointer, then releases it at the previous
        // absolute position. Y increases downwards for USB, upwards for PS/2.
        usb([0, 15, 5], absolute: false)
        expectMove(15, -5)
        tablet(64, 32)
        expectMove(-15, 5)
        usb([0, 127, 127], absolute: false)
        expectMove(127, -127)
        tablet(127, 63)
        precondition(mouse.count == 0)
        for byte: UInt8 in [0x18, 128, 127] { mouse.ps2(byte) }
        expectMove(-128, 127)
        tablet(0, 0)
        precondition(mouse.count == 0)
        tablet(64, 32)
        expectMove(64, -32)
    }

    static func main() {
        testUSB()
        testTabletClickTarget()
        testPointerSwitching()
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
        print("FreeBSD sysmouse packets, PS/2 and USB input, protocol levels, faults and overflow passed")
    }
}
