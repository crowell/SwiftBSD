func matches(_ bytes: Span<UInt8>, _ name: StaticString) -> Bool {
    name.withUTF8Buffer { buffer in
        let text = unsafe buffer.span
        guard text.count == bytes.count else { return false }
        for i in 0..<text.count where text[i] != bytes[i] { return false }
        return true
    }
}

private func systemName() {
    Console.write("SwiftBSD-M armv7em Cortex-M4 ")
    #if XIAO
    Console.write("XIAO nRF52840\n")
    #else
    Console.write("QEMU MPS2-AN386\n")
    #endif
}

func decimal(_ value: UInt32) {
    if value >= 10 { decimal(value / 10) }
    uart_write(48 + UInt8(value % 10))
}

private func device(_ line: Span<UInt8>) -> Bool {
    line.withUnsafeBufferPointer { buffer in
        unsafe device_command(buffer.baseAddress, UInt32(buffer.count)) != 0
    }
}

private func execute(_ line: Span<UInt8>) {
    var start = 0, end = line.count
    while start < end && line[start] == 32 { start += 1 }
    while end > start && line[end - 1] == 32 { end -= 1 }
    if start == end { return }
    var split = start
    while split < end && line[split] != 32 { split += 1 }
    let command = line.extracting(start..<split)
    while split < end && line[split] == 32 { split += 1 }
    let args = line.extracting(split..<end)

    #if WITH_NATIVE
    if line.extracting(start..<end).withUnsafeBufferPointer({ buffer in
        unsafe native_command(buffer.baseAddress, UInt32(buffer.count)) != 0
    }) { return }
    #endif
    if matches(command, "echo") {
        for i in 0..<args.count { uart_write(args[i]) }
        uart_write(10)
    } else if matches(command, "led") {
        let mode: Int32
        if args.isEmpty { mode = -1 }
        else if matches(args, "blink") { mode = 2 }
        else if matches(args, "on") { mode = 1 }
        else if matches(args, "off") { mode = 0 }
        else { Console.write("usage: led [on|off|blink]\n"); return }
        let state = led_mode(mode)
        if state & 2 != 0 { Console.write("blink ") }
        Console.write(state & 1 != 0 ? "on\n" : "off\n")
    } else if jobs(command, args) {
        return
    } else if matches(command, "uname") && (args.isEmpty || matches(args, "-a")) {
        systemName()
    } else if device(line.extracting(start..<end)) {
        return
    } else if !args.isEmpty {
        Console.write("unexpected arguments\n")
    } else if matches(command, "help") || matches(command, "?") {
        Console.write("help  uname [-a]  echo [text]  uptime  led [on|off|blink]  reboot\n")
        Console.write("ps  jobs  kill PID  spin &  count MS &  blink MS &  sleep MS [&]\n")
        Console.write("fs status  fs format CONFIRM  ls  df  cat  write  append  rm\n")
        Console.write("gpio mode|read|write  adc  i2c read|write|reg  spi xfer\n")
        Console.write("ble [on|off|status|recv|send TEXT]\n")
        Console.write("imu on|off|status|read  mic on|off|status|read\n")
        #if WITH_NATIVE
        Console.write("sh  rescue --list  rescue CMD  /rescue/CMD  native stats  pipes | < > >>\n")
        #endif
        #if WITH_211BSD
        Console.write("bsd [program args]  bsd -c COMMAND  bsd list|stats\n")
        #endif
        Console.write("web start|status|stop\n")
        Console.write("ls /  cat PATH  write PATH TEXT  run PATH [&]  ./NAME [&]  last  upload\n")
    } else if matches(command, "uptime") {
        decimal(milliseconds())
        Console.write(" ms\n")
    } else if matches(command, "reboot") {
        Console.write("rebooting\n")
        reboot()
    } else {
        Console.write("unknown command (try help)\n")
    }
}

private struct Shell {
    private var line = InlineArray<96, UInt8>(repeating: 0)
    private var count = 0
    private var afterCR = false
    private var discard = false

    mutating func accept(_ input: Int32) {
        let skipLF = afterCR && input == 10
        afterCR = input == 13
        if skipLF { return }
        switch input {
        case 3, 21: // Ctrl-C or Ctrl-U
            upload_cancel()
            Console.write(input == 3 ? "^C\n" : "^U\n")
        case 10, 13:
            uart_write(10)
            if discard {
                upload_cancel()
                Console.write("input overflow, line discarded\n")
            } else {
                execute(line.span.extracting(0..<count))
            }
        case -3: // A USB terminal opened. Start with an empty line.
            upload_cancel()
            systemName()
            Console.write("Type help for commands.\n")
        case -2:
            discard = true
            return
        case 8, 127:
            if count > 0 && !discard {
                count -= 1
                Console.write("\u{8} \u{8}")
            }
            return
        case 9, 32...126:
            if count == line.count { discard = true }
            if !discard {
                let byte = input == 9 ? 32 : UInt8(input)
                line[count] = byte
                count += 1
                uart_write(byte)
            }
            return
        default:
            return
        }
        count = 0
        discard = false
        Console.write("swiftbsd-m# ")
    }
}

@_cdecl("swift_main")
func swiftMain() {
    var shell = Shell()
    _ = led_mode(2)
    #if WITH_211BSD
    pdp_startup()
    #endif
    systemName()
    Console.write("Type help for commands.\nswiftbsd-m# ")
    while true {
        let input = board_read()
        if input == -1 { task_sleep(1) }
        else { shell.accept(input) }
    }
}
