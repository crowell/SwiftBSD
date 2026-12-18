#if VIRTIO && STORAGE && PACKAGES && XFCE
// Recognize only the installer's two-partition layout. The data range
// comes from the physical capacity and fixed constants, never from an
// unchecked on-disk pointer. Leave the final MiB for the backup GPT.
enum InstalledDisk {
    static let overhead: UInt64 = 1 << 21 // one GiB in 512-byte sectors
    static let start = overhead - 2048
    static let prefixBytes = 34 * 512

    static func supported(_ sectors: UInt64) -> Bool {
        sectors >= 5 * overhead && DataVolume.supported(sectors - overhead)
    }

    // The installer writes ASCII names as UTF-16LE, padded with NULs.
    private static func named(_ entry: Span<UInt8>, _ name: String) -> Bool {
        let ascii = name.utf8Span.span
        for i in 0..<36 {
            let byte = i < ascii.count ? ascii[i] : 0
            if entry[56 + 2 * i] != byte || entry[57 + 2 * i] != 0 { return false }
        }
        return true
    }

    static func valid(_ prefix: inout MutableSpan<UInt8>, sectors: UInt64) -> Bool {
        guard supported(sectors), prefix.count == prefixBytes,
              prefix[510] == 0x55, prefix[511] == 0xaa,
              prefix[446] == 0, prefix[450] == 0xee,
              prefix.span.littleWord(at: 454) == (sectors - 1) << 32 | 1 else { return false }
        for i in 462..<510 where prefix[i] != 0 { return false }

        // The CRC field must be zero during calculation. The following
        // reserved word must be zero too. Only the DMA copy is modified.
        let checksum = prefix.span.littleWord(at: 512 + 16)
        prefix.storeWord(0, at: 512 + 16)
        let header = prefix.span.extracting(512..<(512 + 92))
        let entries = prefix.span.extracting(1024..<prefixBytes)
        guard header.extracting(0..<8).equals("EFI PART"),
              header.littleWord(at: 8) == (92 << 32) | 0x10000,
              DataVolume.crc(header) == checksum,
              header.littleWord(at: 24) == 1, header.littleWord(at: 32) == sectors - 1,
              header.littleWord(at: 40) == 34, header.littleWord(at: 48) == sectors - 34,
              header.littleWord(at: 56) | header.littleWord(at: 64) != 0,
              header.littleWord(at: 72) == 2,
              header.littleWord(at: 80) == (128 << 32) | 128,
              DataVolume.crc(entries) == header.littleWord(at: 84) >> 32 else { return false }

        let esp = entries.extracting(0..<128), data = entries.extracting(128..<256)
        let espEnd = esp.littleWord(at: 40)
        // EFI System Partition, followed by SwiftBSD Data
        // (3d84bc35-a87e-46c5-bacd-a0c139cdd333), in GPT byte order.
        guard esp.littleWord(at: 0) == 0x11d2_f81f_c12a_7328,
              esp.littleWord(at: 8) == 0x3bc9_3ec9_a000_4bba,
              esp.littleWord(at: 32) == 2048, espEnd >= 79 * 2048 - 1, espEnd < start,
              (espEnd + 2049) % (16 * 2048) == 0,
              esp.littleWord(at: 48) == 0, named(esp, "SwiftBSD"),
              data.littleWord(at: 0) == 0x46c5_a87e_3d84_bc35,
              data.littleWord(at: 8) == 0x33d3_cd39_c1a0_cdba,
              data.littleWord(at: 32) == start, data.littleWord(at: 40) == sectors - 2049,
              data.littleWord(at: 48) == 0, named(data, "SwiftBSD Data"),
              esp.littleWord(at: 16) | esp.littleWord(at: 24) != 0,
              data.littleWord(at: 16) | data.littleWord(at: 24) != 0,
              !DataVolume.same(esp.extracting(16..<32), data.extracting(16..<32)) else { return false }
        for i in 256..<entries.count where entries[i] != 0 { return false }
        return true
    }
}
#endif
