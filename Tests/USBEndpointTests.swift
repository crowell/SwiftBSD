@main
enum USBEndpointTests {
    static func main() {
        USBHost.test()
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
        let cfg: [UInt8] = [
            9, 2, 32, 0, 1, 1, 0, 128, 50,
            9, 4, 0, 0, 2, 8, 6, 80, 0,
            7, 5, 129, 2, 0, 2, 0, 7, 5, 2, 2, 0, 2, 0
        ]
        let disk = USBStorageInterface(cfg.span, speed: 3)!
        precondition(disk.input == 1 && disk.output == 2 && disk.packet == 512)
        for (index, byte) in [(2, 31), (4, 2), (14, 3), (16, 98), (20, 128),
                              (21, 3), (23, 4), (27, 130), (28, 1)] {
            var bad = cfg
            bad[index] = UInt8(byte)
            precondition(USBStorageInterface(bad.span, speed: 3) == nil)
        }
        let read = USBStorageCommand(.read, tag: 0x1234, lba: 0x12345678, count: 1024)!
        var cbw = [UInt8](repeating: 255, count: 31)
        var bytes = cbw.mutableSpan
        read.encode(&bytes)
        precondition(cbw == [85,83,66,67,52,18,0,0,0,4,0,0,128,0,10,40,0,18,52,86,120,0,0,2,0,0,0,0,0,0,0])
        var csw: [UInt8] = [85,83,66,83,52,18,0,0,0,0,0,0,0]
        precondition(read.status(csw.span) == true)
        csw[8] = 1
        precondition(read.status(csw.span) == nil)
        csw[12] = 1
        precondition(read.status(csw.span) == false)
        csw[4] = 0
        precondition(read.status(csw.span) == nil)
        let media = USBMedia(unit: 0, slot: 1, generation: 1, start: 0, sectors: 4096, slice: 0)
        var mbr = [UInt8](repeating: 0, count: 512)
        mbr[510] = 85; mbr[511] = 170; mbr[450] = 12; mbr[455] = 8; mbr[459] = 8
        let part = media.partition(mbr.span, 1)!
        precondition(part.lba(2047 * 512, count: 512) == 4095)
        precondition(part.lba(2047 * 512, count: 1024) == nil)
        mbr[458] = 1
        precondition(media.partition(mbr.span, 1) == nil)
        print("USB HID, bulk transport and disk bounds passed")
    }
}
