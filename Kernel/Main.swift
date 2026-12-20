#if (XFCE || NATIVE_DISK) && (SINGLE_USER || VM_CHECKS)
// The desktop runs one scheduler for /sbin/init. The VM fixture runs
// /bin/echo and a non-forking shell command in sequence.
// Keep its thread and process tables off the boot stack.
private nonisolated(unsafe) var desktopScheduler = Scheduler()
#endif

private func launch(_ path: StaticString, _ arg: StaticString?, _ second: StaticString?,
                    _ bytes: Span<UInt8>, environment: inout KernelEnvironment,
                    timerOnline: Bool, asInit: Bool = false) {
    SMP.acquireKernel()
    defer { SMP.releaseKernel() }
    UserSpace.activate(asInit ? 0 : 1)
    guard let executable = Executable.load(bytes),
          let sp = UserSpace.prepare(executable, path, arg, second)
    else { Console.failure("loading FreeBSD ELF") }
    Console.write("FreeBSD user "); Console.write(path)
    if executable.image.interpreted { Console.write(" via ld-elf.so.1") }
    Console.write(" entry="); Console.hex(executable.start); Console.write("\n")
    var process = Process(path: path, asInit: asInit)
    process.memory = executable.memory
    process.resources.timerOnline = timerOnline
    #if (XFCE || NATIVE_DISK) && (SINGLE_USER || VM_CHECKS)
    let status = unsafe desktopScheduler.run(process, pc: executable.start, stack: sp, environment: &environment)
    #else
    var scheduler = Scheduler()
    let status = scheduler.run(process, pc: executable.start, stack: sp, environment: &environment)
    #endif
    Console.write("exit="); Console.hex(status); Console.write("\n")
    guard status == 0 else { Console.failure("user program returned an error") }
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
    #if XFCE && PACKAGES && arch(arm64)
    guard hardware.ramSize >= 4 << 30 else { Console.failure("desktop packages need 4 GiB") }
    #elseif FULL_BASE && arch(arm64)
    guard hardware.ramSize >= 2 << 30 else { Console.failure("full base needs 2 GiB") }
    #endif
    #if XFCE && PACKAGES && arch(arm64)
    UserSpace.initialize(upperGiB: min(3, (hardware.ramSize >> 30) - 3))
    #else
    UserSpace.initialize()
    #endif
    SMP.start()
    #if DRIVER_CHECKS
    guard DriverBusChecks.run() else { Console.failure("driver bus checks") }
    Console.write("Driver bus checks passed\n")
    #endif
    #if arch(x86_64) && (DRIVER_CHECKS || INTEL_DRIVERS)
    IntelPCI.discover()
    #endif
    #if VM_CHECKS
    KernelLockChecks.run()
    SMP.acquireKernel()
    AddressSpaceChecks.run()
    MemoryChecks.run()
    SMP.releaseKernel()
    #endif
    #if FULL_BASE
    guard BaseImage.active else { Console.failure("missing or invalid base image") }
    #if !NATIVE_DISK
    Console.write("FreeBSD base mounted read-only\n")
    #endif
    #endif
    SystemInfo.start()
    #if NATIVE_DISK
    if !NativeFiles.start() { Console.write("FreeBSD base mounted read-only\n") }
    #endif
    #if STORAGE
    if Filesystem.mountData() {
        #if NATIVE_DISK && XFCE && PACKAGES
        if NativeDesktop.active { Console.write("Desktop storage on native root\n") }
        else { Console.write("Mounted /data on virtio-blk\n") }
        #else
        Console.write("Mounted /data on virtio-blk\n")
        #endif
    } else { Console.write("Data disk unavailable or invalid, /data offline\n") }
    #endif
    #if GRAPHICS && FRAMEBUFFER
    Framebuffer.start()
    #elseif GRAPHICS
    Display.start()
    #endif
    #if NETWORK
    if Network.initialize() { Console.write("IPv4 online\n") }
    else { Console.write("IPv4 offline\n") }
    #endif
    let timerOnline = enable_preemption() != 0
    SMP.enableUsers(timerOnline)
    #if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
    // The secondary CPUs reserve their low-bank stacks before scanout.
    if VirtioGPU.available { KMS.start() }
    #endif
    if timerOnline { Console.write("Timer preemption online\n") }
    Console.write("MMU online\n")
    var environment = KernelEnvironment()
    #if SINGLE_USER
    guard World.withFile("/sbin/init", { bytes in
        #if MULTIUSER
        launch("/sbin/init", nil, nil, bytes, environment: &environment, timerOnline: timerOnline, asInit: true)
        #else
        launch("/sbin/init", "-s", nil, bytes, environment: &environment, timerOnline: timerOnline, asInit: true)
        #endif
        return true
    }) == true else { Console.failure("missing init") }
    #else
    #if XFCE && VM_CHECKS
    // Both programs already live in world.bin. Keep the desktop fixture
    // within the normal kernel region without embedding a second userland.
    guard World.withFile("/bin/echo", { bytes in
        launch("/bin/echo", "hello", "SwiftBSD", bytes, environment: &environment, timerOnline: timerOnline)
        return true
    }) == true else { Console.failure("missing /bin/echo") }
    #else
    Platform.withRescue { launch("/rescue/echo", "hello", "SwiftBSD", $0, environment: &environment, timerOnline: timerOnline) }
    #endif
    guard World.withFile("/bin/sh", { bytes in
        launch("/bin/sh", "-c", "echo FreeBSD shell; echo $((6 * 7)); pwd", bytes, environment: &environment, timerOnline: timerOnline)
        #if INTERACTIVE
        launch("/bin/sh", "-i", "+m", bytes, environment: &environment, timerOnline: timerOnline)
        #endif
        return true
    }) == true else { Console.failure("missing /bin/sh") }
    #endif
    power_off()
}
