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

// Firmware copied the PCI location, SATA or NVMe node, HD() and the
// register BAR descriptor from the controller that loaded this kernel.
// Keep the same identity through PCI setup, GPT checks and VFS mount.
struct IntelDiskPath {
    enum Transport { case virtio, ahci, nvme }
    static let window: UInt64 = 0xc400_0000
    let transport: Transport
    let selector, unit: UInt32
    let address, length: UInt64
    private let first, sectors, low, high: UInt64

    init?(_ record: Span<UInt8>) {
        guard record.count == 128, record[2] == 1, record[64] == 2, record[65] == 2,
              record.gptWord(24) == 0x0000_0002_002a_0104 else { return nil }
        selector = 0x8000_0000 | UInt32(record[0]) << 16 | UInt32(record[1]) << 8
        first = record.gptWord(32)
        sectors = record.gptWord(40)
        low = record.gptWord(48)
        high = record.gptWord(56)
        guard low | high != 0, first >= 34, sectors >= 2 else { return nil }
        let node = record.gptWord(8)
        if node == 0 {
            guard selector == 0x8000_2800 else { return nil }
            transport = .virtio
            unit = 0
            address = 0
            length = 0
            return
        }
        if node & 0xffff_ffff == 0x000a_1203 {
            let multiplier = node >> 48
            guard multiplier == 0xffff || multiplier == 0x8000,
                  record[16] == 0, record[17] == 0 else { return nil }
            transport = .ahci
            unit = UInt32(node >> 32 & 0xffff)
            guard unit < 32 else { return nil }
        } else {
            guard node & 0xffff_ffff == 0x0010_1703 else { return nil }
            transport = .nvme
            unit = UInt32(node >> 32)
            guard unit != 0, unit != .max else { return nil }
        }
        // ACPI QWord address space descriptor, memory, no PCI translation.
        guard record.gptWord(72) & 0xffff_ffff == 0x0000_2b8a,
              record.gptWord(102) == 0 else { return nil }
        address = record.gptWord(86)
        length = record.gptWord(110)
        // Exclude both kernel RAM and the desktop high frame reservations.
        // Use at most 256 KiB, including doorbells. Never assume a whole
        // page of registers exists for an AHCI controller with a short BAR.
        // Q35 with a split at 2 GiB can place the AHCI BAR exactly at
        // 0x80000000. The login reservation ends there at the latest.
        #if PACKAGES && XFCE
        let minimum: UInt64 = 0x9000_0000
        #else
        let minimum: UInt64 = 0x8000_0000
        #endif
        guard address >= minimum, address < 1 << 48, address & 511 == 0,
              length >= 512, length <= (1 << 48) - address,
              length & (length - 1) == 0, address & (length - 1) == 0,
              address + length <= 1 << 32 || address >= 7 << 30,
              transport != .ahci || (address < 1 << 32 && length >= 0x180 + UInt64(unit) * 128),
              transport != .nvme || length >= 8192 else { return nil }
    }

    func matches(_ layout: NativeGPT) -> Bool {
        first == layout.start && sectors == layout.sectors &&
        low == layout.rootIDLow && high == layout.rootIDHigh
    }
}

struct NativeGPT: Equatable {
    static let length = 33 * 512
    let start, sectors, packages, packageSectors: UInt64
    let zfs: Bool
    let rootIDLow, rootIDHigh: UInt64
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
        rootIDLow = root.gptWord(16)
        rootIDHigh = root.gptWord(24)
        zfs = kind == 0x11d6_6ecf_516e_7cba
        start = root.gptWord(32)
        let end = root.gptWord(40)
        guard esp.gptWord(0) == 0x11d2_f81f_c12a_7328, esp.gptWord(8) == 0x3bc9_3ec9_a000_4bba,
              esp.gptWord(32) >= first, esp.gptWord(32) <= esp.gptWord(40), esp.gptWord(40) < start,
              zfs || kind == 0x11d6_6ecf_516e_7cb6, root.gptWord(8) == 0x2b71_092d_0200_f88f,
              rootIDLow | rootIDHigh != 0, start < end, end <= last,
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
        lhs.rootIDLow == rhs.rootIDLow && lhs.rootIDHigh == rhs.rootIDHigh &&
        lhs.first == rhs.first && lhs.last == rhs.last &&
        lhs.guidLo == rhs.guidLo && lhs.guidHi == rhs.guidHi && lhs.crc == rhs.crc
    }
}
#endif
