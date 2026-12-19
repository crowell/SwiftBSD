// Flattened device tree v17, QEMU virt. Read big-endian cells without
// assuming the firmware buffer has native alignment.
private extension Span where Element == UInt8 {
    func cell(_ i: Int) -> UInt32 {
        UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 |
        UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }

    func pair(_ i: Int) -> UInt64 {
        UInt64(cell(i)) << 32 | UInt64(cell(i + 4))
    }

    // All names are short ASCII literals, including the terminating NUL.
    func matches(_ literal: String, at i: Int, before end: Int) -> Bool {
        let text = literal.utf8Span.span
        guard text.count <= end - i else { return false }
        for n in 0..<text.count where self[i + n] != text[n] { return false }
        return true
    }
}

// The ARM64 boot path copies this value before enabling the MMU.
// Keep vector loads and stores naturally aligned in that memory type.
@_alignment(16)
struct DeviceTree {
    let ramBase: UInt64
    let ramSize: UInt64
    let uartBase: UInt64
    let virtual: Bool
    private let ecam: Range<UInt64>?

    // QEMU virt has one PCI host starting at bus zero. Return only a
    // single endpoint's 4 KiB configuration page within its ECAM.
    func pciConfig(_ selector: UInt64) -> UInt64? {
        guard let ecam, selector < 65536, selector < (ecam.upperBound - ecam.lowerBound) >> 12 else { return nil }
        return ecam.lowerBound + (selector << 12)
    }

    // Only direct children of the root use the physical address space.
    // Do not interpret register addresses behind a bus without translation.
    private struct Node {
        var reg: Range<Int>?
        var ecam = false
        var buses: Range<Int>?
        var memory: Bool?
        var pl011: Bool?
        var enabled: Bool?
    }

    static func parse(_ bytes: Span<UInt8>) -> DeviceTree? {
        guard bytes.count >= 40, bytes.cell(0) == 0xd00dfeed,
              bytes.cell(20) == 17, bytes.cell(24) <= 17 else { return nil }
        // All offsets and lengths are UInt32, widened before arithmetic.
        let total = Int(bytes.cell(4))
        var cursor = Int(bytes.cell(8))
        let names = Int(bytes.cell(12))
        let reserve = Int(bytes.cell(16))
        let namesEnd = names + Int(bytes.cell(32))
        let end = cursor + Int(bytes.cell(36))
        guard total <= bytes.count, reserve >= 40, reserve & 7 == 0,
              reserve + 16 <= cursor, cursor & 3 == 0, end & 3 == 0,
              end <= names, names < namesEnd, namesEnd <= total,
              bytes[namesEnd - 1] == 0,
              // Boot currently supports only an empty reservation map.
              bytes.pair(reserve) == 0, bytes.pair(reserve + 8) == 0 else { return nil }

        var depth = 0
        var rootSeen = false
        var propertiesAllowed = false
        var addressCells = false
        var sizeCells = false
        var virtual = false
        var node = Node()
        var ram: Range<UInt64>?
        var uart: Range<UInt64>?
        var ecam: Range<UInt64>?
        while cursor < end {
            let token = bytes.cell(cursor)
            cursor += 4
            switch token {
            case 1: // FDT_BEGIN_NODE
                guard cursor < end, (bytes[cursor] == 0) == (depth == 0) else { return nil }
                if depth == 0 {
                    guard !rootSeen else { return nil }
                    rootSeen = true
                } else if depth == 1 {
                    guard addressCells, sizeCells else { return nil }
                    node = Node()
                }
                while cursor < end && bytes[cursor] != 0 { cursor += 1 }
                guard cursor < end else { return nil }
                cursor = (cursor + 4) & ~3
                depth += 1
                propertiesAllowed = true
            case 2: // FDT_END_NODE
                guard depth > 0 else { return nil }
                if depth == 2, node.enabled != false, node.memory == true || node.pl011 == true {
                    guard let reg = node.reg, reg.count == 16 else { return nil }
                    let base = bytes.pair(reg.lowerBound)
                    let size = bytes.pair(reg.lowerBound + 8)
                    guard size > 0, size <= UInt64.max - base else { return nil }
                    if node.memory == true {
                        guard ram == nil, node.pl011 != true else { return nil }
                        ram = base..<(base + size)
                    } else {
                        guard uart == nil, base & 3 == 0, size >= 0x1c else { return nil }
                        uart = base..<(base + size)
                    }
                }
                if depth == 2, node.enabled != false, node.ecam,
                   let reg = node.reg, reg.count == 16, let buses = node.buses,
                   buses.count == 8, bytes.cell(buses.lowerBound) == 0 {
                    let base = bytes.pair(reg.lowerBound)
                    let size = bytes.pair(reg.lowerBound + 8)
                    let last = bytes.cell(buses.lowerBound + 4)
                    if ecam == nil, last < 256, base >= 0x1000_0000, base & 0xfffff == 0,
                       size == (UInt64(last) + 1) << 20, base <= (1 << 48) - size {
                        ecam = base..<(base + size)
                    }
                }
                depth -= 1
                propertiesAllowed = false
            case 3: // FDT_PROP
                guard propertiesAllowed, cursor <= end - 8 else { return nil }
                let length = Int(bytes.cell(cursor))
                let name = names + Int(bytes.cell(cursor + 4))
                let value = cursor + 8
                let limit = value + length
                guard name < namesEnd, bytes[name] != 0, limit <= end else { return nil }
                cursor = (limit + 3) & ~3
                if depth == 1 {
                    if bytes.matches("#address-cells\0", at: name, before: namesEnd) {
                        guard !addressCells, length == 4, bytes.cell(value) == 2 else { return nil }
                        addressCells = true
                    } else if bytes.matches("#size-cells\0", at: name, before: namesEnd) {
                        guard !sizeCells, length == 4, bytes.cell(value) == 2 else { return nil }
                        sizeCells = true
                    } else if bytes.matches("compatible\0", at: name, before: namesEnd) {
                        // This is QEMU virt's machine compatibility string.
                        for i in value..<limit where i == value || bytes[i - 1] == 0 {
                            if bytes.matches("linux,dummy-virt\0", at: i, before: limit) { virtual = true }
                        }
                    }
                } else if depth == 2 {
                    if bytes.matches("reg\0", at: name, before: namesEnd) {
                        guard node.reg == nil else { return nil }
                        node.reg = value..<limit
                    } else if bytes.matches("bus-range\0", at: name, before: namesEnd) {
                        guard node.buses == nil else { return nil }
                        node.buses = value..<limit
                    } else if bytes.matches("device_type\0", at: name, before: namesEnd) {
                        guard node.memory == nil, length > 0, bytes[limit - 1] == 0 else { return nil }
                        node.memory = length == 7 && bytes.matches("memory\0", at: value, before: limit)
                    } else if bytes.matches("compatible\0", at: name, before: namesEnd) {
                        guard node.pl011 == nil, length > 0, bytes[limit - 1] == 0 else { return nil }
                        node.pl011 = false
                        for i in value..<limit where i == value || bytes[i - 1] == 0 {
                            if bytes.matches("pci-host-ecam-generic\0", at: i, before: limit) { node.ecam = true }
                            if bytes.matches("arm,pl011\0", at: i, before: limit) { node.pl011 = true }
                        }
                    } else if bytes.matches("status\0", at: name, before: namesEnd) {
                        guard node.enabled == nil, length > 0, bytes[limit - 1] == 0 else { return nil }
                        node.enabled = (length == 5 && bytes.matches("okay\0", at: value, before: limit)) ||
                                       (length == 3 && bytes.matches("ok\0", at: value, before: limit))
                    }
                }
            case 4: continue // FDT_NOP
            case 9: // FDT_END
                guard cursor == end, depth == 0, let ram, let uart,
                      !ram.overlaps(uart) else { return nil }
                return DeviceTree(ramBase: ram.lowerBound, ramSize: ram.upperBound - ram.lowerBound,
                                  uartBase: uart.lowerBound, virtual: virtual,
                                  ecam: ecam.flatMap { $0.overlaps(ram) || $0.overlaps(uart) ? nil : $0 })
            default: return nil
            }
        }
        return nil
    }
}
