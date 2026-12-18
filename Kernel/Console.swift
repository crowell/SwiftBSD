enum Console {
    private static func put(_ byte: UInt8) {
        #if arch(x86_64) && !GRAPHICS
        IntelConsole.write(byte)
        #else
        uart_write(byte)
        #endif
    }

    static func write(_ message: StaticString) {
        message.withUTF8Buffer { bytes in
            // StaticString guarantees these bytes for the duration of the call.
            let text = unsafe bytes.span
            for i in 0..<text.count { put(text[i]) }
        }
    }

    static func writePath(_ path: String) {
        let bytes = path.utf8Span.span
        for i in 0..<bytes.count { put(bytes[i]) }
    }

    static func hex(_ value: UInt64) {
        write("0x")
        var shift = 60
        while shift > 0, value >> shift == 0 { shift -= 4 }
        while shift >= 0 {
            let digit = UInt8(value >> shift & 15)
            put(digit < 10 ? 48 + digit : 87 + digit)
            shift -= 4
        }
    }

    static func failure(_ reason: StaticString) -> Never {
        write("FAIL ")
        write(reason)
        write("\n")
        power_off()
    }

    static func fault(_ esr: UInt64, _ pc: UInt64, _ far: UInt64) -> Never {
        write("ESR="); hex(esr)
        write(" PC="); hex(pc)
        write(" FAR="); hex(far)
        write("\n")
        power_off()
    }
}

@_cdecl("kernel_fault")
func kernelFault(_ esr: UInt64, _ pc: UInt64, _ far: UInt64) {
    Console.write("FAIL EL1 ")
    Console.fault(esr, pc, far)
}
