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
                    let driver = DriverBus.match(
                        vendor: UInt16(truncatingIfNeeded: id), device: UInt16(id >> 16),
                        subvendor: UInt16(truncatingIfNeeded: subsystem),
                        subdevice: UInt16(subsystem >> 16), baseClass: baseClass)
                    switch driver {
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
                    Console.hex(UInt64((address >> 8) & 0xffff))
                    Console.write(" id=")
                    Console.hex(UInt64(id))
                    Console.write(" subsystem=")
                    Console.hex(UInt64(subsystem))
                    Console.write("\n")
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

    private static func present(_ id: UInt32) -> Bool {
        let vendor = id & 0xffff
        return vendor != 0 && vendor != 0xffff
    }
}
#endif
