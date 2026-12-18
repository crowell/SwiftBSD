// FreeBSD 15.2 LP64 sys/resource.h and sys/wait.h. Keep page ownership
// separate from residency. Shared image and zero pages are resident in
// each process, while an uncommitted reservation has no backing page.
struct MemoryUsage {
    #if arch(x86_64)
    // The break is dataBase + data. Fork copies these together, and
    // successful exec replaces both with the main ELF's data segment.
    var dataBase: UInt64 = 0
    #endif
    var text: UInt64 = 0
    var data: UInt64 = 0
    var stack: UInt64 = 0
    var resident: UInt64 = 0
    var virtual: UInt64 = 0
    var peak: UInt64 = 0

    // Only called after the VM has validated and installed the whole range.
    mutating func mapped(_ length: UInt64, reservation: Bool = false, replacing: Bool = false) {
        let rounded = (length + 4095) & ~4095
        if !replacing { virtual += rounded }
        if !reservation {
            resident += rounded
            peak = max(peak, resident)
        }
    }

    mutating func unmapped(resident backed: Bool) {
        virtual -= 4096
        if backed { resident -= 4096 }
    }
}
