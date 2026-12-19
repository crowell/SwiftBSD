#if NATIVE_DISK && !XFCE
// The emulated USB input devices expose one HID interface and a single
// interrupt IN endpoint. Reject composite, alternate and vendor layouts.
// The tablet has no boot protocol. Only accept its QEMU report geometry.
struct USBEndpoint {
    enum Kind { case keyboard, mouse, tablet }
    let kind: Kind
    let number, interval, packet, configuration: UInt8

    init?(_ bytes: Span<UInt8>) {
        guard bytes.count >= 9, bytes[0] == 9, bytes[1] == 2,
              Int(bytes[2]) + 256 * Int(bytes[3]) == bytes.count,
              bytes[4] == 1, bytes[5] != 0 else { return nil }
        var offset = 9
        var type: Kind?
        var endpoint: Int?
        while offset < bytes.count {
            let size = Int(bytes[offset])
            guard size >= 2, size <= bytes.count - offset else { return nil }
            switch bytes[offset + 1] {
            case 4:
                guard type == nil, size == 9, bytes[offset + 2] == 0,
                      bytes[offset + 3] == 0, bytes[offset + 4] == 1,
                      bytes[offset + 5] == 3 else { return nil }
                switch (bytes[offset + 6], bytes[offset + 7]) {
                case (1, 1): type = .keyboard
                case (1, 2): type = .mouse
                case (0, 0): type = .tablet
                default: return nil
                }
            case 0x21:
                guard type != nil, size >= 9 else { return nil }
            case 5:
                guard type != nil, endpoint == nil, size == 7 else { return nil }
                endpoint = offset
            default: return nil
            }
            offset += size
        }
        guard let type, let index = endpoint, bytes[index + 2] & 0xf0 == 0x80,
              bytes[index + 2] & 15 != 0, bytes[index + 3] == 3,
              bytes[index + 5] == 0, bytes[index + 6] > 0 else { return nil }
        let length = bytes[index + 4]
        switch type {
        case .keyboard, .tablet: guard length == 8 else { return nil }
        case .mouse: guard length == 3 || length == 4 else { return nil }
        }
        kind = type
        number = bytes[index + 2] & 15
        packet = length
        interval = bytes[index + 6]
        configuration = bytes[5]
    }

    #if hasFeature(Embedded)
    func deliver(_ report: Span<UInt8>) {
        guard report.count <= Int(packet) else { return }
        switch kind {
        case .keyboard: _ = USBInput.keyboard(report)
        case .mouse: _ = USBInput.mouse(report)
        case .tablet: _ = USBInput.tablet(report)
        }
    }
    #endif
}
#endif
