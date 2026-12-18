// FreeBSD bsdinstall uses a 128-by-128 GPT, ESP first and UFS2 or
// FreeBSD ZFS second. Optionally a third partition backs the desktop
// package volume. Never derive a writable range solely from a type GUID.
#if NATIVE_DISK || NATIVE_BOOT_IO
private extension Span where Element == UInt8 {
    func gptWord(_ i: Int) -> UInt64 {
        var value: UInt64 = 0
        for j in 0..<8 { value |= UInt64(self[i + j]) << (j * 8) }
        return value
    }
    func gptCRC(zero: Int = -4) -> UInt64 {
        var crc: UInt32 = .max
        for i in 0..<count {
            if i < zero || i >= zero + 4 { crc ^= UInt32(self[i]) }
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xedb88320) }
        }
        return UInt64(~crc)
    }
}

struct NativeGPT: Equatable {
    static let length = 33 * 512
    let start, sectors, packages, packageSectors: UInt64
    let zfs: Bool
    private let guidLo, guidHi, crc, first, last: UInt64

    // The primary header precedes its array. The backup follows it.
    init?(_ bytes: Span<UInt8>, capacity: UInt64, backup: Bool) {
        guard bytes.count == Self.length, capacity >= 1024, capacity < 1 << 48 else { return nil }
        let index = backup ? 32 * 512 : 0
        let h = bytes.extracting(index..<(index + 92))
        let offset = backup ? 0 : 512
        let table = bytes.extracting(offset..<(offset + 16384))
        guidLo = h.gptWord(56)
        guidHi = h.gptWord(64)
        crc = h.gptWord(84) >> 32
        first = h.gptWord(40)
        last = h.gptWord(48)
        guard h.gptWord(0) == 0x5452_4150_2049_4645,
              h.gptWord(8) == (92 << 32) | 65536, h.gptWord(16) == h.gptCRC(zero: 16),
              h.gptWord(24) == (backup ? capacity - 1 : 1),
              h.gptWord(32) == (backup ? 1 : capacity - 1),
              first >= 34, first <= last, last <= capacity - 34, guidLo | guidHi != 0,
              h.gptWord(72) == (backup ? capacity - 33 : 2),
              h.gptWord(80) == (128 << 32) | 128, crc == table.gptCRC() else { return nil }
        let esp = table.extracting(0..<128), root = table.extracting(128..<256)
        let kind = root.gptWord(0)
        zfs = kind == 0x11d6_6ecf_516e_7cba
        start = root.gptWord(32)
        let end = root.gptWord(40)
        guard esp.gptWord(0) == 0x11d2_f81f_c12a_7328, esp.gptWord(8) == 0x3bc9_3ec9_a000_4bba,
              esp.gptWord(32) >= first, esp.gptWord(32) <= esp.gptWord(40), esp.gptWord(40) < start,
              zfs || kind == 0x11d6_6ecf_516e_7cb6, root.gptWord(8) == 0x2b71_092d_0200_f88f,
              root.gptWord(16) | root.gptWord(24) != 0, start < end, end <= last,
              root.gptWord(48) & (1 << 60) == 0 else { return nil }
        sectors = end - start + 1
        let data = table.extracting(256..<384)
        if data.gptWord(0) != 0 {
            packages = data.gptWord(32)
            let dataEnd = data.gptWord(40)
            guard data.gptWord(0) == 0x46c5_a87e_3d84_bc35, data.gptWord(8) == 0x33d3_cd39_c1a0_cdba,
                  data.gptWord(16) | data.gptWord(24) != 0, data.gptWord(48) == 0,
                  end < packages, packages < dataEnd, dataEnd <= last else { return nil }
            packageSectors = dataEnd - packages + 1
        } else {
            packages = 0
            packageSectors = 0
        }
        for i in (packages == 0 ? 256 : 384)..<table.count where table[i] != 0 { return nil }
    }

    static func == (lhs: NativeGPT, rhs: NativeGPT) -> Bool {
        lhs.start == rhs.start && lhs.sectors == rhs.sectors && lhs.zfs == rhs.zfs &&
        lhs.packages == rhs.packages && lhs.packageSectors == rhs.packageSectors &&
        lhs.first == rhs.first && lhs.last == rhs.last &&
        lhs.guidLo == rhs.guidLo && lhs.guidHi == rhs.guidHi && lhs.crc == rhs.crc
    }
}
#endif
