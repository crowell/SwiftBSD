#if (NATIVE_DISK && FRAMEBUFFER && !XFCE) || !hasFeature(Embedded)
// USB HID boot protocol. The host controller passes a bounded view of
// completed reports. All retained state is ordinary kernel-owned data.
struct USBKeyboard {
    private var held = InlineArray<6, UInt8>(repeating: 0)
    private var modifiers: UInt8 = 0

    // HID keyboard page (0x07) to the same key codes as virtio-input.
    private static func code(_ usage: UInt8) -> Int? {
        switch usage {
        case 0x04...0x1d: // A...Z
            let table: InlineArray<26, UInt8> = [
                30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50,
                49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44
            ]
            return Int(table[Int(usage) - 4])
        case 0x1e...0x27: return Int(usage) - 0x1c // 1...0
        case 0x28...0x39: // Enter through Caps Lock
            let table: InlineArray<18, UInt8> = [
                28, 1, 14, 15, 57, 12, 13, 26, 27, 43, 43, 39, 40, 41, 51, 52, 53, 58
            ]
            return Int(table[Int(usage) - 0x28])
        case 0x3a...0x43: return Int(usage) + 1 // F1...F10
        case 0x44, 0x45: return Int(usage) + 19 // F11, F12
        case 0x47: return 70 // Scroll Lock
        case 0x49...0x64: // navigation and numeric keypad
            let table: InlineArray<28, UInt8> = [
                110, 102, 104, 111, 107, 109, 106, 105, 108, 103,
                69, 98, 55, 74, 78, 96, 79, 80, 81, 75, 76, 77, 71, 72, 73, 82, 83, 86
            ]
            return Int(table[Int(usage) - 0x49])
        case 0x65: return 127 // application menu
        default: return nil
        }
    }

    private static func contains(_ values: Span<UInt8>, _ code: UInt8) -> Bool {
        for i in 0..<values.count where values[i] == code { return true }
        return false
    }

    // USB reports the complete set of held keys. A rollover report is
    // not a release. Ignore duplicates and reordering within a report.
    mutating func receive(_ report: Span<UInt8>, key: (Int, Bool) -> Void) -> Bool {
        guard report.count == 8, report[1] == 0 else { return false }
        var next = InlineArray<6, UInt8>(repeating: 0)
        for i in 0..<6 {
            let usage = report[i + 2]
            if (1...3).contains(usage) { return false }
            guard let code = Self.code(usage) else { continue }
            let value = UInt8(code)
            if !Self.contains(next.span, value) { next[i] = value }
        }
        // Deliver releases before changing the modifier state and makes
        // afterwards. This also handles a complete chord in one report.
        for i in 0..<6 where held[i] != 0 && !Self.contains(next.span, held[i]) {
            key(Int(held[i]), false)
        }
        let bits: InlineArray<8, Int> = [29, 42, 56, 125, 97, 54, 100, 126]
        let changed = modifiers ^ report[0]
        for i in 0..<8 where (changed & modifiers) & (1 << i) != 0 { key(bits[i], false) }
        for i in 0..<8 where (changed & report[0]) & (1 << i) != 0 { key(bits[i], true) }
        for i in 0..<6 where next[i] != 0 && !Self.contains(held.span, next[i]) {
            key(Int(next[i]), true)
        }
        held = next
        modifiers = report[0]
        return true
    }
}

struct USBPointer {
    let x: Int, y: Int
    let buttons: UInt8
    let wheel: Int
    let absolute: Bool

    init?(_ report: Span<UInt8>, absolute: Bool) {
        let required = absolute ? 5 : 3
        guard report.count == required || report.count == required + 1 else { return nil }
        self.absolute = absolute
        buttons = report[0] & 7
        if absolute {
            x = Int(report[1]) | (Int(report[2]) << 8)
            y = Int(report[3]) | (Int(report[4]) << 8)
            guard x < 32768 && y < 32768 else { return nil }
        } else {
            x = Int(Int8(bitPattern: report[1]))
            y = Int(Int8(bitPattern: report[2]))
        }
        // HID uses positive for wheel-up. SysMouse uses negative.
        wheel = report.count == required ? 0 : min(127, -Int(Int8(bitPattern: report[required])))
    }
}

#if hasFeature(Embedded)
enum USBInput {
    private nonisolated(unsafe) static var keys = USBKeyboard()

    @discardableResult
    static func keyboard(_ report: Span<UInt8>) -> Bool {
        unsafe keys.receive(report, key: Framebuffer.usbKey)
    }

    @discardableResult
    static func mouse(_ report: Span<UInt8>) -> Bool {
        guard let event = USBPointer(report, absolute: false) else { return false }
        Framebuffer.usbPointer(event)
        return true
    }

    @discardableResult
    static func tablet(_ report: Span<UInt8>) -> Bool {
        guard let event = USBPointer(report, absolute: true) else { return false }
        Framebuffer.usbPointer(event)
        return true
    }
}
#endif
#endif
