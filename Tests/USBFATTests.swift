// Memory-backed transport for a small, flat FAT32 test image.
enum USBHost {
    static let medium = USBMedia(unit: 0, slot: 4, generation: 1, start: 0,
                                 sectors: 66592, slice: 0)
    static var sectors = [Int: [UInt8]]()
    static var fault: Int?

    static func read(_ disk: USBMedia, sector: Int, into bytes: inout MutableSpan<UInt8>) -> Bool {
        precondition(disk == medium && sector >= 0 && sector < medium.sectors && bytes.count == 512)
        if let data = sectors[sector] {
            for j in 0..<512 { bytes[j] = data[j] }
        } else { bytes.update(repeating: 0) }
        return true
    }

    static func write(_ disk: USBMedia, sector: Int, bytes: Span<UInt8>) -> Bool {
        precondition(disk == medium && sector >= 0 && sector < medium.sectors && bytes.count == 512)
        if fault == sector { return false }
        var block = [UInt8](repeating: 0, count: 512)
        for j in 0..<512 { block[j] = bytes[j] }
        sectors[sector] = block
        return true
    }

    static func sync(_ disk: USBMedia) -> Bool { disk == medium }

    static func test() {
        func set(_ sector: Int, _ offset: Int, _ word: Int, _ n: Int = 4) {
            for i in 0..<n {
                sectors[sector, default: [UInt8](repeating: 0, count: 512)][offset + i] =
                    UInt8(truncatingIfNeeded: word >> (i * 8))
            }
        }
        set(0, 510, 0xaa55, 2)
        set(0, 11, 512, 2)
        set(0, 13, 1, 1)
        set(0, 14, 32, 2)
        set(0, 16, 2, 1)
        set(0, 32, Int(medium.sectors))
        set(0, 36, 512)
        set(0, 44, 2)
        set(0, 48, 1, 2)
        set(1, 0, 0x41615252)
        set(1, 484, 0x61417272)
        set(1, 508, 0xaa550000)
        for sector in [32, 544] {
            set(sector, 0, 0x0ffffff8)
            set(sector, 4, 0x0fffffff)
            set(sector, 8, 0x0fffffff)
        }
        var fs = USBFAT(medium)!
        precondition(fs.load { _, _ in false } && fs.free == 65533)
        precondition(fs.create("../x".utf8Span.span) == nil)
        var entry = fs.create("one.bin".utf8Span.span)!
        let data = (0..<65536).map { UInt8(truncatingIfNeeded: $0) }
        precondition(fs.replace(&entry, bytes: data.span))
        precondition(fs.free == 65533 - 128)
        precondition(sectors[1]![488..<492].allSatisfy { $0 == 255 })
        var mounted = USBFAT(medium)!
        var count = 0
        precondition(mounted.load { file, name in
            count += 1
            return file.first == entry.first && file.size == data.count && name.count == 7
        })
        precondition(count == 1)
        precondition(mounted.contents(entry) { offset, bytes in
            for j in 0..<bytes.count { precondition(data[offset + j] == bytes[j]) }
        })
        precondition(mounted.replace(&entry, bytes: data.span.extracting(0..<17)))
        precondition(mounted.free == 65532)
        precondition(mounted.replace(&entry, bytes: Span()) && mounted.free == 65533)
        set(544, 12, 5)
        precondition(USBFAT(medium) == nil)
        set(544, 12, 0)
        // An interrupted directory switch must not leave a clean volume.
        fault = 1056
        precondition(!mounted.replace(&entry, bytes: data.span))
        precondition(mounted.failed && USBFAT(medium) == nil)
        print("USB FAT32 allocation, replacement, truncation and interruption passed")
    }
}
