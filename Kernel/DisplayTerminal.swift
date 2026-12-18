#if GRAPHICS || (arch(x86_64) && hasFeature(Embedded))
// Bounded VT100 subset for a single 80x24 FreeBSD console. No sequence
// may allocate, move outside the grid or alter desktop state.
struct DisplayTerminal {
    static let colors: InlineArray<8, UInt32> = [
        0x273449, 0xff847e, 0x74e5b7, 0xffd583, 0x8eb3ff, 0xf3a4ed, 0x80dfeb, 0xe2edf8
    ]
    var cells = InlineArray<1920, UInt16>(repeating: 0)
    private(set) var x = 0, y = 0
    private(set) var cursor = true
    private var savedX = 0, savedY = 0
    private var ink: UInt16 = 7
    private var escape = 0
    private var part = 0
    private var parameters = InlineArray<8, Int>(repeating: 0)
    private var special = false

    mutating func write(_ byte: UInt8) {
        if byte == 27 { escape = 1; return }
        if escape == 1 {
            escape = 0
            switch byte {
            case 91:
                escape = 2
                part = 0
                special = false
                for i in 0..<parameters.count { parameters[i] = 0 }
            case 93: escape = 3 // OSC through BEL or ST
            case 40, 41: escape = 4 // charset
            case 55: savedX = x; savedY = y
            case 56: x = savedX; y = savedY
            default: break
            }
            return
        }
        if escape == 2 {
            if byte >= 48 && byte <= 57 {
                parameters[part] = min(999, parameters[part] * 10 + Int(byte - 48))
            } else if byte == 59 {
                part = min(7, part + 1)
            } else if byte == 63 {
                special = true
            } else if byte >= 64 {
                control(byte)
                escape = 0
            }
            return
        }
        if escape != 0 {
            if escape == 4 || byte == 7 { escape = 0 }
            return
        }
        switch byte {
        case 8: x = max(0, x - 1)
        case 9: x = min(79, (x + 8) & ~7)
        case 10, 11, 12: advance()
        case 13: x = 0
        case 32...126:
            if x == 80 { advance() }
            cells[y * 80 + x] = UInt16(byte) | (ink << 8)
            x += 1
        default: break
        }
    }

    private mutating func advance() {
        x = 0
        if y < 23 { y += 1; return }
        for i in 0..<1840 { cells[i] = cells[i + 80] }
        for i in 1840..<1920 { cells[i] = 0 }
    }

    private mutating func control(_ final: UInt8) {
        let arg = parameters[0]
        if special {
            if arg == 25 && (final == 104 || final == 108) { cursor = final == 104 }
            return
        }
        let step = max(1, arg)
        switch final {
        case 65: y = max(0, y - step)
        case 66: y = min(23, y + step)
        case 67: x = min(79, x + step)
        case 68: x = max(0, x - step)
        case 71: x = min(79, step - 1)
        case 72, 102:
            y = min(23, step - 1)
            x = min(79, max(0, parameters[1] - 1))
        case 74, 75:
            let position = y * 80 + min(x, 79)
            let start = arg == 0 ? position : final == 74 ? 0 : y * 80
            let end = arg == 1 ? position + 1 : final == 74 ? cells.count : (y + 1) * 80
            for i in start..<end { cells[i] = 0 }
        case 109:
            for i in 0...part {
                let color = parameters[i]
                if color == 0 || color == 39 { ink = 7 }
                if color >= 30 && color <= 37 { ink = UInt16(color - 30) }
                if color >= 90 && color <= 97 { ink = UInt16(color - 90) }
            }
        default: break
        }
    }
}

struct DisplayKeyboard {
    private var shifts = 0
    private var controls = 0
    private var caps = false
    // Return one US-layout ASCII byte for a make event. ARM virtio-input
    // key codes match translated PS/2 set 1 for the alphanumeric section.
    mutating func translate(_ key: Int, down: Bool) -> UInt8? {
        switch key {
        case 42, 54:
            let bit = key == 42 ? 1 : 2
            shifts = down ? shifts | bit : shifts & ~bit
            return nil
        case 29, 97:
            let bit = key == 29 ? 1 : 2
            controls = down ? controls | bit : controls & ~bit
            return nil
        case 58:
            if down { caps.toggle() }
            return nil
        default: break
        }
        guard down else { return nil }
        switch key {
        case 1: return 27
        case 14: return 127
        case 15: return 9
        case 28: return 13
        case 57: return 32
        default: break
        }
        let normal = #"  1234567890-=  qwertyuiop[]  asdfghjkl;'` \zxcvbnm,./"#
        let upper = #"  !@#$%^&*()_+  QWERTYUIOP{}  ASDFGHJKL:"~ |ZXCVBNM<>?"#
        let raw = normal.utf8Span.span
        guard key >= 0 && key < raw.count, raw[key] != 32 else { return nil }
        let letter = raw[key] >= 97 && raw[key] <= 122
        let byte = (shifts != 0) != (caps && letter) ? upper.utf8Span.span[key] : raw[key]
        if controls != 0 { return byte & 31 }
        return byte
    }
}
#endif
