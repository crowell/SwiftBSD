#if NATIVE_DISK && !XFCE
// SCSI transparent command set over USB Bulk-Only Transport. Endpoint
// addresses belong to one alternate setting, never to the device as a whole.
struct USBStorageInterface {
    let configuration, number, input, output: UInt8
    let packet: UInt16

    init?(_ b: Span<UInt8>, speed: UInt64) {
        guard b.count >= 9, b[0] == 9, b[1] == 2, b[5] != 0,
              Int(b[2]) + 256 * Int(b[3]) == b.count, b[4] > 0,
              speed == 3 || speed == 4 else { return nil }
        let size: UInt16 = speed == 4 ? 1024 : 512
        var seen: UInt32 = 0
        var selected: UInt8?
        var receiving: UInt8 = 0, sending: UInt8 = 0
        var bound = false, remaining = 0, offset = 9
        while offset < b.count {
            let n = Int(b[offset])
            guard n >= 2 && n <= b.count - offset else { return nil }
            switch b[offset + 1] {
            case 4:
                guard n == 9, remaining == 0 else { return nil }
                let id = b[offset + 2]
                guard id < 32, b[offset + 3] == 0, seen & (1 << id) == 0 else { return nil }
                seen |= 1 << id
                remaining = Int(b[offset + 4])
                bound = b[offset + 5] == 8 && b[offset + 6] == 6 && b[offset + 7] == 0x50
                if bound {
                    guard remaining == 2 && selected == nil else { return nil }
                    selected = id
                }
            case 5:
                guard n >= 7 && remaining > 0 else { return nil }
                remaining -= 1
                if bound {
                    let address = b[offset + 2]
                    guard n == 7, address & 0x70 == 0, address & 15 != 0, b[offset + 3] == 2,
                          UInt16(b[offset + 4]) | UInt16(b[offset + 5]) << 8 == size else { return nil }
                    if address & 128 != 0 { receiving = address & 15 }
                    else { sending = address }
                }
            case 48: // SuperSpeed endpoint companion
                guard speed == 4 && n == 6 else { return nil }
            default:
                if bound { return nil }
            }
            offset += n
        }
        guard remaining == 0, seen.nonzeroBitCount == Int(b[4]), let selected,
              receiving > 0, sending > 0 else { return nil }
        number = selected
        configuration = b[5]
        input = receiving
        output = sending
        packet = size
    }
}

struct USBStorageCommand {
    enum Operation: UInt8 {
        case sense = 3, inquiry = 0x12, capacity = 0x25, read = 0x28, write = 0x2a, sync = 0x35
    }
    let op: Operation
    let tag: UInt32
    let lba: UInt32
    let length: Int
    var input: Bool { op != .write && length > 0 }

    init?(_ operation: Operation, tag: UInt32, lba: UInt64 = 0, count: Int = 0) {
        guard lba <= UInt32.max, tag != 0 else { return nil }
        switch operation {
        case .sense: length = 18
        case .inquiry: length = 36
        case .capacity: length = 8
        case .sync: length = 0
        case .read, .write:
            guard count > 0 && count <= 32768 && count % 512 == 0,
                  lba + UInt64(count / 512) <= 1 << 32 else { return nil }
            length = count
        }
        self.tag = tag
        self.op = operation
        self.lba = UInt32(lba)
    }

    func encode(_ b: inout MutableSpan<UInt8>) {
        precondition(b.count == 31)
        b.update(repeating: 0)
        b[0] = 85; b[1] = 83; b[2] = 66; b[3] = 67
        for i in 0..<4 {
            b[4 + i] = UInt8(truncatingIfNeeded: tag >> (i * 8))
            b[8 + i] = UInt8(truncatingIfNeeded: length >> (i * 8))
        }
        b[12] = input ? 128 : 0
        b[14] = 10
        b[15] = op.rawValue
        switch op {
        case .sense, .inquiry: b[14] = 6; b[19] = UInt8(length)
        case .read, .write:
            for i in 0..<4 { b[17 + i] = UInt8(truncatingIfNeeded: lba >> (24 - i * 8)) }
            b[23] = UInt8(length / 512)
        case .capacity, .sync: break
        }
    }

    // A transport error invalidates the slot. A command failure permits
    // REQUEST SENSE. Successful block transfers require zero residue.
    func status(_ b: Span<UInt8>) -> Bool? {
        guard b.count == 13, b[0] == 85, b[1] == 83, b[2] == 66, b[3] == 83 else { return nil }
        for i in 0..<4 where b[4 + i] != UInt8(truncatingIfNeeded: tag >> (i * 8)) { return nil }
        if b[12] == 1 { return false }
        guard b[12] == 0, b[8] | b[9] | b[10] | b[11] == 0 else { return nil }
        return true
    }

    static func capacity(_ b: Span<UInt8>) -> UInt64? {
        guard b.count == 8, b[4] == 0, b[5] == 0, b[6] == 2, b[7] == 0 else { return nil }
        var last: UInt64 = 0
        for i in 0..<4 { last = (last << 8) | UInt64(b[i]) }
        guard last < UInt32.max else { return nil }
        return last + 1
    }
}

// An open description refers to one incarnation. Reusing a USB slot or
// /dev/da number must never redirect an old descriptor to new media.
struct USBMedia: Equatable {
    let unit, slot: Int
    let generation, start, sectors: UInt64
    let slice: Int

    static func == (a: USBMedia, b: USBMedia) -> Bool {
        // A generation is unique across the controller. Compare the
        // physical range as well before accepting an old descriptor.
        let mismatch = (a.generation ^ b.generation) | (a.start ^ b.start) | (a.sectors ^ b.sectors)
        return mismatch == 0 && a.slot == b.slot && a.unit == b.unit && a.slice == b.slice
    }

    func lba(_ offset: UInt64, count: Int) -> UInt64? {
        guard count > 0, count % 512 == 0, offset & 511 == 0,
              offset / 512 < sectors, UInt64(count / 512) <= sectors - offset / 512 else { return nil }
        return start + offset / 512
    }

    func partition(_ mbr: Span<UInt8>, _ index: Int) -> USBMedia? {
        guard slice == 0, mbr.count == 512, mbr[510] == 0x55, mbr[511] == 0xaa,
              index >= 1 && index <= 4 else { return nil }
        let base = 446 + (index - 1) * 16
        guard mbr[base] & 127 == 0, mbr[base + 4] != 0, mbr[base + 4] != 0xee else { return nil }
        var first: UInt64 = 0, length: UInt64 = 0
        for i in 0..<4 {
            first |= UInt64(mbr[base + 8 + i]) << (8 * i)
            length |= UInt64(mbr[base + 12 + i]) << (8 * i)
        }
        guard first > 0, length > 0, first < sectors, length <= sectors - first else { return nil }
        return USBMedia(unit: unit, slot: slot, generation: generation, start: first, sectors: length, slice: index)
    }
}
#endif
