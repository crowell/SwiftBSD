#if (GRAPHICS && FRAMEBUFFER) || !hasFeature(Embedded)
// FreeBSD sys/sys/mouse.h, sys/dev/vt/vt_sysmouse.c. This seat provides
// absolute coordinates and one button. Xorg consumes relative packets.
struct SystemMouse {
    private var x = 512, y = 384
    private var pressed = false
    private var extended = false
    private var queue = InlineArray<128, UInt64>(repeating: 0)
    private var head = 0
    private(set) var count = 0
    private var width: Int { extended ? 8 : 5 }

    mutating func update(_ px: Int, _ py: Int, _ down: Bool) {
        guard (0..<1024).contains(px), (0..<768).contains(py) else { return }
        // Each axis uses two signed octets with Y pointing up. Bound both
        // below 0x80 in magnitude so neither resembles the sync byte.
        while x != px || y != py || pressed != down {
            let dx = min(240, max(-240, px - x)), dy = min(240, max(-240, y - py))
            var packet: UInt64 = down ? 0x83 : 0x87
            packet |= UInt64(UInt8(truncatingIfNeeded: dx >> 1)) << 8
            packet |= UInt64(UInt8(truncatingIfNeeded: dy >> 1)) << 16
            packet |= UInt64(UInt8(truncatingIfNeeded: dx - (dx >> 1))) << 24
            packet |= UInt64(UInt8(truncatingIfNeeded: dy - (dy >> 1))) << 32
            packet |= 0x7f00_0000_0000_0000 // no wheel or extra buttons
            // Preserve the latest button state even if a reader falls behind.
            if count == queue.count { head = (head + 1) % queue.count; count -= 1 }
            queue[(head + count) % queue.count] = packet
            count += 1
            x += dx
            y -= dy
            pressed = down
        }
    }

    mutating func read(_ address: UInt64, _ bytes: UInt64) -> ResultCode {
        guard bytes <= Int.max else { return .error(22) }
        let size = width
        guard bytes >= size else { return .value(0) }
        guard count > 0 else { return .error(35) }
        let frames = min(count, Int(bytes) / size)
        let copied = UInt64(frames * size)
        guard UserSpace.write(address, copied, { output in
            for i in 0..<frames {
                let value = queue[(head + i) % queue.count]
                for j in 0..<size {
                    output[i * size + j] = UInt8(truncatingIfNeeded: value >> (j * 8))
                }
            }
        }) else { return .error(14) }
        head = (head + frames) % queue.count
        count -= frames
        return .value(copied)
    }

    mutating func ioctl(_ command: UInt64, _ address: UInt64) -> ResultCode {
        switch command {
        case 0x4014_4d01, 0x401c_4d02: // MOUSE_GETHWINFO, MOUSE_GETMODE
            let hw = command == 0x4014_4d01
            let values: InlineArray<7, UInt32> = hw
                ? [1, 4, 0, 0, 0, 0, 0] // MOUSE_IF_SYSMOUSE
                : [extended ? 12 : 1, .max, .max, 0, extended ? 1 : 0, UInt32(width), 0x80f8]
            return UserSpace.write(address, hw ? 20 : 28) { output in
                for i in 0..<output.count {
                    output[i] = UInt8(truncatingIfNeeded: values[i / 4] >> (8 * (i % 4)))
                }
            } ? .value(0) : .error(14)
        case 0x4004_4d04: // MOUSE_GETLEVEL
            return UserSpace.write(address, 4) { output in
                output[0] = extended ? 1 : 0
                for i in 1...3 { output[i] = 0 }
            } ? .value(0) : .error(14)
        case 0x8004_4d05, 0x801c_4d03: // MOUSE_SETLEVEL, MOUSE_SETMODE
            let mode = command == 0x801c_4d03
            guard let level = UserSpace.read(address, mode ? 28 : 4, { data -> UInt32 in
                var n: UInt32 = 0
                for i in 0..<4 { n |= UInt32(data[(mode ? 16 : 0) + i]) << (8 * i) }
                return n
            }) else { return .error(14) }
            if mode && level == .max { return .value(0) }
            guard level <= 1 else { return .error(22) }
            extended = level != 0
            return .value(0)
        default: return .error(25)
        }
    }
}
#endif
