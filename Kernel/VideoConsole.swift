#if hasFeature(Embedded) && ((arch(x86_64) && !GRAPHICS) || (NATIVE_DISK && FRAMEBUFFER && !XFCE))
// A single boot CPU polls the text console. The optional graphics VT
// takes over the display and keyboard until the last close, leaving the
// serial console available. No firmware callbacks after ExitBootServices.
enum VideoConsole {
    #if arch(x86_64)
    static let window: UInt64 = 0xc000_0000
    #else
    static var window: UInt64 { display_frame() }
    #endif
    private nonisolated(unsafe) static var screen = Screen()
    private nonisolated(unsafe) static var keys = Keyboard()

    #if GOP
    private(set) nonisolated(unsafe) static var video: Framebuffer.Surface?
    #endif
    #if FRAMEBUFFER
    private nonisolated(unsafe) static var leased = false

    static func selectVT(graphics: Bool, keyboard: Bool) {
        if unsafe keyboard != leased {
            unsafe keys = Keyboard(enabled: keys.enabled)
            unsafe leased = keyboard
        }
        if unsafe screen.graphics != graphics {
            unsafe screen.graphics = graphics
            if !graphics {
                unsafe screen.clear()
                unsafe screen.drawn = InlineArray(repeating: .max)
                unsafe screen.render()
            }
        }
    }
    #endif

    static func start(physical: UInt64, width: Int, height: Int, stride: Int, flags: UInt64) {
        let scale = min(width / 640, height / 384)
        let origin = (height - scale * 384) / 2 * stride + (width - scale * 640) / 2
        unsafe screen = Screen(count: height * stride, stride: stride, scale: scale,
                               origin: origin, rgb: flags & 4 != 0)
        unsafe keys.enabled = flags & 2 != 0
        #if GOP
        unsafe video = Framebuffer.Surface(base: physical, width: UInt64(width), height: UInt64(height),
                                           stride: UInt64(stride) * 4, rgb: flags & 4 != 0)
        #endif
        unsafe screen.clear()
        // The first kernel banner went to serial before the window existed.
        #if arch(x86_64)
        let banner: StaticString = "SwiftBSD | x86_64 | UEFI console\n"
        #else
        let banner: StaticString = "SwiftBSD | ARM64 | UEFI console\n"
        #endif
        banner.withUTF8Buffer { bytes in
            let text = unsafe bytes.span
            for i in 0..<text.count { unsafe screen.write(text[i]) }
        }
    }

    static func write(_ byte: UInt8) {
        uart_write(byte)
        unsafe screen.write(byte)
    }

    #if FRAMEBUFFER
    static func key(_ code: Int, down: Bool) {
        unsafe keys.event(code, down: down)
    }
    #endif
    #if GOP
    static var hasPS2: Bool { unsafe keys.enabled }
    static func scan(_ byte: UInt8) {
        unsafe keys.scan(byte)
    }
    #endif

    private static func poll() -> Bool {
        #if FRAMEBUFFER
        if unsafe leased { return false }
        #endif
        if unsafe keys.count > 0 { return true }
        #if FRAMEBUFFER
        // A USB keyboard can be the only device on this seat.
        _ = Framebuffer.poll()
        if unsafe keys.count > 0 { return true }
        if Framebuffer.available { return false }
        #endif
        #if arch(x86_64)
        guard unsafe keys.enabled else { return false }
        for _ in 0..<16 {
            let code = x86_keyboard_poll()
            if code < 0 { break }
            unsafe keys.scan(UInt8(code))
            if unsafe keys.count > 0 { break }
        }
        #endif
        return unsafe keys.count > 0
    }

    static func ready() -> UInt8 { poll() ? 1 : uart_ready() }

    static func read() -> UInt8 {
        while true {
            if poll() { return unsafe keys.take() }
            if uart_ready() != 0 { return uart_read() }
        }
    }

    private struct Keyboard {
        var enabled = false
        var keyboard = DisplayKeyboard()
        var pending = InlineArray<256, UInt8>(repeating: 0)
        var head = 0
        var count = 0

        #if arch(x86_64)
        var extended = false
        var pauseBytes = 0

        mutating func scan(_ byte: UInt8) {
            if pauseBytes > 0 { pauseBytes -= 1; return }
            if byte == 0xe1 { pauseBytes = 5; return }
            if byte == 0xe0 { extended = true; return }
            var code = Int(byte & 127)
            if extended {
                extended = false
                switch code {
                case 29: code = 97  // right control
                case 28, 53: break // keypad Enter, divide
                case 72: code = 103
                case 80: code = 108
                case 77: code = 106
                case 75: code = 105
                default: return
                }
            }
            event(code, down: byte < 128)
        }
        #endif

        mutating func enqueue(_ byte: UInt8) {
            pending[(head + count) % pending.count] = byte
            count += 1
        }

        // Keep translated input across repeated readiness checks. One
        // virtio batch can contain several keystrokes and arrow sequences.
        mutating func event(_ code: Int, down: Bool) {
            switch code {
            case 103, 108, 106, 105:
                guard down && count <= pending.count - 3 else { return }
                enqueue(0x1b)
                enqueue(0x5b)
                enqueue(code == 103 ? 65 : code == 108 ? 66 : code == 106 ? 67 : 68)
            default:
                let symbol = code == 96 ? 28 : code == 98 ? 53 : code
                if let byte = keyboard.translate(symbol, down: down), count < pending.count { enqueue(byte) }
            }
        }

        mutating func take() -> UInt8 {
            let byte = pending[head]
            head = (head + 1) % pending.count
            count -= 1
            return byte
        }
    }

    private struct Screen {
        var count = 0, stride = 0, scale = 0, origin = 0
        var rgb = false
        var graphics = false
        var terminal = DisplayTerminal()
        var drawn = InlineArray<1920, UInt16>(repeating: 0)

        func clear() {
            let base = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(window))!
            unsafe base.initialize(repeating: 0, count: count)
        }

        // Keep the text grid in ordinary RAM. Only changed cells need
        // writes to uncached device memory, even when the cursor moves.
        mutating func write(_ byte: UInt8) {
            guard count > 0 else { return }
            terminal.write(byte)
            if !graphics { render() }
        }

        mutating func render() {
            let cursor = terminal.cursor ? terminal.y * 80 + min(79, terminal.x) : -1
            let base = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(window))!
            let buffer = unsafe UnsafeMutableBufferPointer(start: base, count: count)
            var pixels = unsafe buffer.mutableSpan
            for i in 0..<drawn.count {
                let cell = terminal.cells[i] | (i == cursor ? 0x8000 : 0)
                if drawn[i] == cell { continue }
                drawn[i] = cell
                let start = origin + scale * ((i / 80) * 16 * stride + (i % 80) * 8)
                let glyph = max(0, Int(cell & 255) - 32) * 2
                var ink = DisplayTerminal.colors[Int((cell >> 8) & 7)]
                if rgb { ink = ((ink & 255) << 16) | (ink & 0xff00) | (ink >> 16) }
                for y in 0..<16 {
                    let bits = DisplayFont.rows[glyph + y / 8] >> (56 - y % 8 * 8)
                    for dy in 0..<scale {
                        let row = start + (y * scale + dy) * stride
                        for x in 0..<8 {
                            let on = (bits & (128 >> x)) != 0
                            let color = i == cursor && y >= 14 ? 0xffffff : on ? ink : 0
                            for dx in 0..<scale { pixels[row + x * scale + dx] = color }
                        }
                    }
                }
            }
        }
    }
}
#endif

#if GOP
// The same x86 port accessors as the legacy PCI transport. Leave the
// firmware keyboard mode intact. Bound waits for absent mouse hardware.
enum PS2Controller {
    private static func send(_ value: UInt8, to port: UInt32) -> Bool {
        for _ in 0..<4096 {
            let status = virtio_read8(0x64)
            if status == 0xff { return false }
            if status & 2 == 0 {
                virtio_write8(port, value)
                return true
            }
        }
        return false
    }

    private static func command(_ value: UInt8, key: (UInt8) -> Void) -> Bool {
        guard send(0xd4, to: 0x64), send(value, to: 0x60) else { return false }
        for _ in 0..<4096 {
            let status = virtio_read8(0x64)
            if status == 0xff { return false }
            if status & 1 == 0 { continue }
            // A pending scan code (often Return's break byte from
            // starting Xorg) can be ahead of the mouse ACK in the FIFO.
            let reply = virtio_read8(0x60)
            if status & 0xc0 != 0 { continue }
            if status & 0x20 == 0 { key(reply); continue }
            if reply == 0xfa { return true }
        }
        return false
    }

    static func mouse(enable: Bool, key: (UInt8) -> Void) {
        if enable {
            // Enable the auxiliary port. Restore defaults for standard
            // three-byte stream mode before requesting movement reports.
            if send(0xa8, to: 0x64) && command(0xf6, key: key) { _ = command(0xf4, key: key) }
        } else {
            _ = command(0xf5, key: key)
        }
    }
}
#endif
