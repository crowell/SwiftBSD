#if arch(x86_64) && !GRAPHICS && hasFeature(Embedded)
// A single boot CPU polls the console. Only the kernel accesses the GOP
// window, and no firmware entry points are used after ExitBootServices.
enum IntelConsole {
    static let window: UInt64 = 0xc000_0000
    private nonisolated(unsafe) static var screen = Screen()
    private nonisolated(unsafe) static var keys = Keyboard()

    static func start(width: Int, height: Int, stride: Int, flags: UInt64) {
        let scale = min(width / 640, height / 384)
        let origin = (height - scale * 384) / 2 * stride + (width - scale * 640) / 2
        unsafe screen = Screen(count: height * stride, stride: stride, scale: scale,
                               origin: origin, rgb: flags & 4 != 0)
        unsafe keys.enabled = flags & 2 != 0
        unsafe screen.clear()
        // The first kernel banner went to COM1 before the window existed.
        let banner: StaticString = "SwiftBSD | x86_64 | UEFI console\n"
        banner.withUTF8Buffer { bytes in
            let text = unsafe bytes.span
            for i in 0..<text.count { unsafe screen.write(text[i]) }
        }
    }

    static func write(_ byte: UInt8) {
        uart_write(byte)
        unsafe screen.write(byte)
    }

    static func ready() -> UInt8 {
        unsafe keys.poll() ? 1 : uart_ready()
    }

    static func read() -> UInt8 {
        while true {
            if unsafe keys.poll() { return unsafe keys.take() }
            if uart_ready() != 0 { return uart_read() }
        }
    }

    private struct Keyboard {
        var enabled = false
        var keyboard = DisplayKeyboard()
        var extended = false
        var pauseBytes = 0
        var pending: UInt32 = 0
        var count = 0

        // Keep translated input across repeated readiness checks. An
        // extended arrow key expands to the three-byte VT100 sequence.
        mutating func poll() -> Bool {
            if count > 0 { return true }
            guard enabled else { return false }
            for _ in 0..<16 {
                let code = Int(x86_keyboard_poll())
                if code < 0 { return false }
                if pauseBytes > 0 { pauseBytes -= 1; continue }
                if code == 0xe1 { pauseBytes = 5; continue }
                if code == 0xe0 { extended = true; continue }
                let down = code < 128
                var key = code & 127
                if extended {
                    extended = false
                    switch key {
                    case 29: key = 97  // right control
                    case 28, 53: break // keypad Enter, divide
                    case 72, 80, 77, 75:
                        if !down { continue }
                        let final: UInt32 = key == 72 ? 65 : key == 80 ? 66 : key == 77 ? 67 : 68
                        pending = 0x5b1b | (final << 16)
                        count = 3
                        return true
                    default: continue
                    }
                }
                if let byte = keyboard.translate(key, down: down) {
                    pending = UInt32(byte)
                    count = 1
                    return true
                }
            }
            return false
        }

        mutating func take() -> UInt8 {
            let byte = UInt8(truncatingIfNeeded: pending)
            pending >>= 8
            count -= 1
            return byte
        }
    }

    private struct Screen {
        var count = 0, stride = 0, scale = 0, origin = 0
        var rgb = false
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
