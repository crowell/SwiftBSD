private func launch(_ path: StaticString, _ arg: StaticString?, _ second: StaticString?) {
    Platform.withRescue { bytes in
        guard let image = ELFImage.parse(bytes, machine: Platform.machine), UserSpace.load(image, bytes),
              let sp = UserSpace.prepare(image, path, arg, second)
        else { Console.failure("loading FreeBSD ELF") }
        Console.write("FreeBSD user "); Console.write(path)
        Console.write(" entry="); Console.hex(image.entry); Console.write("\n")
        var process = Process()
        let status = process.run(pc: image.entry, stack: sp)
        Console.write("exit="); Console.hex(status); Console.write("\n")
        guard status == 0 else { Console.failure("user program returned an error") }
    }
}

@_cdecl("kernel_main")
func kernelMain() {
    #if arch(x86_64)
    Console.write("SwiftBSD | x86_64 | ring 0\n")
    #else
    Console.write("SwiftBSD | ARM64 | EL1\n")
    guard let hardware = Platform.discover(),
          hardware.ramBase == 0x4000_0000, hardware.ramSize >= 384 << 20,
          hardware.uartBase == 0x0900_0000 else { Console.failure("device tree") }
    Console.write("FDT RAM="); Console.hex(hardware.ramSize)
    Console.write(" PL011="); Console.hex(hardware.uartBase); Console.write("\n")
    #endif
    UserSpace.initialize()
    Console.write("MMU online\n")
    launch("/rescue/echo", "hello", "SwiftBSD")
    launch("/rescue/sh", "-c", "echo FreeBSD shell; echo $((6 * 7)); pwd")
    #if INTERACTIVE
    launch("/rescue/sh", "-i", "+m")
    #endif
    power_off()
}
