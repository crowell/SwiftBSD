#if (GRAPHICS && FRAMEBUFFER) || !hasFeature(Embedded)
// FreeBSD sys/sys/mouse.h, sys/dev/vt/vt_sysmouse.c. This seat provides
// absolute virtio/vmport or HID coordinates and relative PS/2 or HID
// packets. Xorg consumes the same relative SysMouse protocol for all.
struct SystemMouse {
    private var x = 512, y = 384
    private var screenWidth = 1024, screenHeight = 768
    private var held: UInt8 = 0
    private var extended = false
    private var queue = InlineArray<128, UInt64>(repeating: 0)
    private var head = 0
    private(set) var count = 0
    private var width: Int { extended ? 8 : 5 }

    mutating func setScreen(width: Int, height: Int) {
        guard width > 0, height > 0, width <= Int.max / 32768, height <= Int.max / 32768,
              width != screenWidth || height != screenHeight else { return }
        screenWidth = width
        screenHeight = height
        x = width / 2
        y = height / 2
    }

    mutating func update(_ px: Int, _ py: Int, _ down: Bool) {
        guard (0..<screenWidth).contains(px), (0..<screenHeight).contains(py) else { return }
        relative(px - x, y - py, flags: down ? 1 : 0)
    }

    private mutating func enqueue(_ dx: Int, _ dy: Int, buttons: UInt8, wheel: Int = 0) {
        var packet: UInt64 = 0x87 ^ UInt64(buttons)
        packet |= UInt64(UInt8(truncatingIfNeeded: dx >> 1)) << 8
        packet |= UInt64(UInt8(truncatingIfNeeded: dy >> 1)) << 16
        packet |= UInt64(UInt8(truncatingIfNeeded: dx - (dx >> 1))) << 24
        packet |= UInt64(UInt8(truncatingIfNeeded: dy - (dy >> 1))) << 32
        packet |= UInt64((wheel >> 1) & 0x7f) << 40
        packet |= UInt64((wheel - (wheel >> 1)) & 0x7f) << 48
        packet |= 0x7f00_0000_0000_0000 // no extra buttons
        // Preserve the latest button state even if a reader falls behind.
        if count == queue.count { head = (head + 1) % queue.count; count -= 1 }
        queue[(head + count) % queue.count] = packet
        count += 1
    }

    #if GOP || !hasFeature(Embedded)
    private var header: UInt8 = 0
    private var horizontal: UInt8?

    mutating func ps2(_ byte: UInt8) {
        // Standard three-byte packets, movement in signed nine-bit units.
        // Drop unsynchronized bytes and movement flagged as overflow.
        if header == 0 {
            if byte & 8 != 0 { header = byte }
            return
        }
        guard let low = horizontal else { horizontal = byte; return }
        let flags = header
        header = 0
        horizontal = nil
        let dx = flags & 0x40 != 0 ? 0 : Int(low) - (flags & 16 != 0 ? 256 : 0)
        let dy = flags & 0x80 != 0 ? 0 : Int(byte) - (flags & 32 != 0 ? 256 : 0)
        relative(dx, dy, flags: flags)
    }
    #endif

    #if (NATIVE_DISK && !XFCE) || !hasFeature(Embedded)
    mutating func usb(_ event: USBPointer, width: Int, height: Int) {
        setScreen(width: width, height: height)
        if event.absolute {
            let px = event.x * screenWidth / 32768, py = event.y * screenHeight / 32768
            relative(px - x, y - py, flags: event.buttons, wheel: event.wheel)
        } else {
            relative(event.x, -event.y, flags: event.buttons, wheel: event.wheel)
        }
    }
    #endif

    // UTM can switch between captured relative motion and a tablet. Track
    // one cursor across all devices so the next tablet delta starts at the
    // clamped screen position. Preserve the full relative motion for Xorg.
    private mutating func relative(_ horizontal: Int, _ vertical: Int, flags: UInt8, wheel: Int = 0) {
        x = min(screenWidth - 1, max(0, x + horizontal))
        y = min(screenHeight - 1, max(0, y - vertical))
        var dx = horizontal, dy = vertical
        let buttons = ((flags & 1) << 2) | ((flags & 2) >> 1) | ((flags & 4) >> 1)
        // Two signed octets per axis. Neither may resemble the sync byte.
        // A tablet can report a distant target and a click together. Keep
        // the previous button state while traversing intermediate points
        // so Xorg sees the press, release or wheel at the target only.
        while abs(dx) > 240 || abs(dy) > 240 {
            let a = min(240, max(-240, dx)), b = min(240, max(-240, dy))
            enqueue(a, b, buttons: held)
            dx -= a
            dy -= b
        }
        if dx != 0 || dy != 0 || buttons != held || wheel != 0 {
            enqueue(dx, dy, buttons: buttons, wheel: wheel)
            held = buttons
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
            #if NATIVE_DISK && !XFCE
            let buttons: UInt32 = 3
            #else
            let buttons: UInt32 = 1
            #endif
            let values: InlineArray<7, UInt32> = hw
                ? [buttons, 4, 0, 0, 0, 0, 0] // MOUSE_IF_SYSMOUSE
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
