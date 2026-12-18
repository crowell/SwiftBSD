// The BIOS smoke test links no address-space or framebuffer code.
enum IntelConsole {
    static func write(_ byte: UInt8) { uart_write(byte) }
}

// Independent smoke test for the loader and serial port, without a guest.
@_cdecl("kernel_main")
func bootTest() {
    Console.write("SwiftBSD | x86_64 | BIOS | ring 0\r\n")
    Console.write("Kernel data at ")
    Console.hex(writable_start())
    Console.write("\r\n")
    flush_tlb()
    sync_code()
    if cpu_random() == 0 { Console.write("RDRAND unavailable\r\n") }
    Console.write("Embedded Swift boot passed\r\n")
    power_off()
}
