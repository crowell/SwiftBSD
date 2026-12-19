@main
enum USBEndpointTests {
    static func main() {
        let keyboard: [UInt8] = [
            9, 2, 34, 0, 1, 1, 0, 0x80, 50,
            9, 4, 0, 0, 1, 3, 1, 1, 0,
            9, 0x21, 0x11, 1, 0, 1, 0x22, 63, 0,
            7, 5, 0x81, 3, 8, 0, 7
        ]
        let ep = USBEndpoint(keyboard.span)!
        precondition(ep.kind == .keyboard && ep.number == 1 && ep.interval == 7 && ep.packet == 8)
        for n in 0..<keyboard.count {
            var truncated = Array(keyboard.prefix(n))
            if n >= 3 { truncated[2] = UInt8(n) }
            precondition(USBEndpoint(truncated.span) == nil)
        }
        var mouse = keyboard
        mouse[16] = 2
        mouse[31] = 4
        precondition(USBEndpoint(mouse.span)?.kind == .mouse)
        var tablet = keyboard
        tablet[15] = 0
        tablet[16] = 0
        precondition(USBEndpoint(tablet.span)?.kind == .tablet)
        for (index, byte) in [(2, 255), (4, 2), (5, 0), (9, 0), (14, 255), (16, 4),
                              (18, 1), (27, 8), (29, 1), (29, 128), (30, 2), (31, 64), (32, 8), (33, 0)] {
            var bad = keyboard
            bad[index] = UInt8(byte)
            precondition(USBEndpoint(bad.span) == nil)
        }
        print("USB HID endpoint checks passed")
    }
}
