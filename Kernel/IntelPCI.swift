#if arch(x86_64) && (DRIVER_CHECKS || INTEL_DRIVERS)
// Read-only inventory for the optional upstream device-table checks.
// The boot CPU owns the PCI selector throughout this early-boot call.
// Only segment 0 is addressable through configuration mechanism #1.
enum IntelPCI {
    static func discover() {
        let saved = x86_pci_selector()
        var devices: UInt64 = 0
        var matches: UInt64 = 0
        for bus in UInt32(0)..<256 {
            for slot in UInt32(0)..<32 {
                let base = 0x8000_0000 | bus << 16 | slot << 11
                let first = x86_pci_read(base)
                guard present(first) else { continue }
                let header = x86_pci_read(base | 12)
                let functions: UInt32 = header & 0x0080_0000 == 0 ? 1 : 8
                for function in 0..<functions {
                    let address = base | function << 8
                    let id = function == 0 ? first : x86_pci_read(address)
                    guard present(id) else { continue }
                    devices += 1
                    guard id & 0xffff == 0x8086 else { continue }
                    let layout = function == 0 ? header : x86_pci_read(address | 12)
                    // The subsystem DWORD at 0x2c belongs to type 0 only.
                    guard layout & 0x007f_0000 == 0 else { continue }
                    let baseClass = UInt8(x86_pci_read(address | 8) >> 24)
                    guard baseClass == 2 || baseClass == 3 else { continue }
                    let subsystem = x86_pci_read(address | 0x2c)
                    let endpoint = DriverBus.Function(
                        address: UInt16(truncatingIfNeeded: address >> 8),
                        vendor: UInt16(truncatingIfNeeded: id), device: UInt16(id >> 16),
                        subvendor: UInt16(truncatingIfNeeded: subsystem),
                        subdevice: UInt16(subsystem >> 16), baseClass: baseClass)
                    switch endpoint.kind {
                    case .graphics:
                        Console.write("PCI candidate i915")
                        matches += 1
                    case .wireless:
                        Console.write("PCI candidate iwlwifi")
                        matches += 1
                    case nil:
                        Console.write("PCI unmatched")
                    }
                    Console.write(" bdf=")
                    Console.hex(UInt64(endpoint.address))
                    Console.write(" id=")
                    Console.hex(UInt64(id))
                    Console.write(" subsystem=")
                    Console.hex(UInt64(subsystem))
                    Console.write("\n")
                    inspect(endpoint, at: address, id: id)
                }
            }
        }
        x86_pci_restore(saved)
        Console.write("Intel PCI scan devices=")
        Console.hex(devices)
        Console.write(" matches=")
        Console.hex(matches)
        Console.write("\n")
    }

    // The caller has validated a type-0 header and saved the CF8 latch.
    // Reject a disappearing device or a change in decode while reading.
    private static func inspect(_ endpoint: DriverBus.Function, at address: UInt32, id: UInt32) {
        let command = UInt16(truncatingIfNeeded: x86_pci_read(address | 4))
        var bars = InlineArray<6, UInt32>(repeating: 0)
        for i in 0..<bars.count {
            bars[i] = x86_pci_read(address | UInt32(0x10 + i * 4))
        }
        guard x86_pci_read(address) == id,
              UInt16(truncatingIfNeeded: x86_pci_read(address | 4)) == command,
              let resources = DriverBus.Resources(command: command, bars: bars.span) else {
            Console.write("PCI resources unavailable bdf=")
            Console.hex(UInt64(endpoint.address))
            Console.write("\n")
            return
        }
        for i in 0..<bars.count {
            // A zero DWORD alone cannot distinguish an unused slot from
            // an unassigned 32-bit BAR. Report BAR0 even if it is zero.
            guard let bar = resources[i], i == 0 || bars[i] != 0 else { continue }
            Console.write("PCI BAR bdf=")
            Console.hex(UInt64(endpoint.address))
            Console.write(" slot=")
            Console.hex(UInt64(i))
            switch bar.space {
            case .ports: Console.write(" io")
            case .below1MiB: Console.write(" mem20")
            case .memory32: Console.write(" mem32")
            case .memory64: Console.write(" mem64")
            case .invalid: Console.write(" invalid")
            }
            Console.write(" base=")
            Console.hex(bar.base)
            if bar.prefetchable { Console.write(" prefetch") }
            switch bar.state {
            case .assigned: Console.write(" assigned\n")
            case .disabled: Console.write(" disabled\n")
            case .unassigned: Console.write(" unassigned\n")
            case .malformed: Console.write(" malformed\n")
            }
        }
    }

    private static func present(_ id: UInt32) -> Bool {
        let vendor = id & 0xffff
        return vendor != 0 && vendor != 0xffff
    }
}
#endif
