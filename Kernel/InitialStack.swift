// Copy argv then envp before replacing the old address space. Each appended
// string costs its bytes, a NUL and an eight-byte pointer in the stack page.
struct ExecArguments {
    fileprivate static let auxBytes = 40 * 16   // AT_COUNT slots, sys/sys/elf_common.h
    fileprivate static let ps = 4096 - 32       // struct ps_strings, sys/sys/exec.h

    // Room below ps_strings, minus auxv, one page size, argc and two nulls.
    // Charge the pointers against this budget without storing a second vector.
    fileprivate private(set) var storage = InlineArray<3392, UInt8>(repeating: 0)
    fileprivate private(set) var used = 0
    fileprivate private(set) var argc = 0
    fileprivate private(set) var envc = 0

    mutating func append(_ bytes: Span<UInt8>, environment: Bool) -> Bool {
        guard environment ? argc > 0 : envc == 0 else { return false }
        let pointers = (argc + envc + 1) * 8
        guard bytes.count < storage.count - pointers - used else { return false }
        for i in 0..<bytes.count {
            guard bytes[i] != 0 else { return false }
            storage[used + i] = bytes[i]
        }
        storage[used + bytes.count] = 0
        used += bytes.count + 1
        if environment { envc += 1 } else { argc += 1 }
        return true
    }

    fileprivate mutating func literal(_ value: StaticString, environment: Bool = false) -> Bool {
        value.withUTF8Buffer { buffer in
            // StaticString owns this buffer for the duration of the closure.
            let utf8 = unsafe buffer.span
            return append(utf8, environment: environment)
        }
    }
}

// FreeBSD arm64 crt1 reads argc at x0, followed by argv, envp and ELF auxv.
// Use one page at the top of the stack. The stack grows down from its base.
enum InitialStack {
    static func make(_ bytes: inout MutableSpan<UInt8>, base: UInt64, image: ELFImage,
                     program: StaticString, argument: StaticString?, second: StaticString?) -> UInt64? {
        var arguments = ExecArguments()
        guard arguments.literal(program) else { return nil }
        if let argument, !arguments.literal(argument) { return nil }
        if let second, !arguments.literal(second) { return nil }
        guard arguments.literal("PATH=/bin:/usr/bin:/rescue", environment: true) else { return nil }
        guard arguments.literal("TERM=vt100", environment: true) else { return nil }
        return make(&bytes, base: base, image: image, arguments: arguments)
    }

    static func make(_ bytes: inout MutableSpan<UInt8>, base: UInt64, image: ELFImage,
                     arguments: borrowing ExecArguments) -> UInt64? {
        guard bytes.count == 4096, base & 4095 == 0, base <= UInt64.max - 4096,
              arguments.argc > 0 else { return nil }
        let top = base + 4096
        let argc = arguments.argc
        let envc = arguments.envc
        let argv = 8
        let envp = argv + (argc + 1) * 8
        var aux = envp + (envc + 1) * 8
        let pageSizes = aux + ExecArguments.auxBytes
        let ps = ExecArguments.ps
        let strings = pageSizes + 8
        guard arguments.used <= ps - strings else { return nil }

        func word(_ at: Int, _ value: UInt64) {
            for i in 0..<8 {
                bytes[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i))
            }
        }

        word(0, UInt64(argc))
        let path = base + UInt64(strings)
        var slot = argv
        var start = 0
        for i in 0..<arguments.used {
            let byte = arguments.storage[i]
            bytes[strings + i] = byte
            if byte == 0 {
                word(slot, path + UInt64(start))
                start = i + 1
                slot += 8
                if slot == envp - 8 { slot = envp }
            }
        }
        word(envp - 8, 0)
        word(aux - 8, 0)

        word(ps, base + UInt64(argv))
        word(ps + 8, UInt64(argc))
        word(ps + 16, base + UInt64(envp))
        word(ps + 24, UInt64(envc))
        word(pageSizes, 4096)

        // FreeBSD 15.2 sys/kern/imgact_elf.c, freebsd_copyout_auxargs.
        // No AT_CANARY, shared time page or vDSO until those exist.
        func entry(_ key: UInt64, _ value: UInt64) {
            word(aux, key)
            word(aux + 8, value)
            aux += 16
        }
        entry(3, image.phdr)            // AT_PHDR
        entry(4, 56)                    // AT_PHENT
        entry(5, UInt64(image.phnum))   // AT_PHNUM
        entry(6, 4096)                  // AT_PAGESZ
        entry(8, 0)                     // AT_FLAGS
        entry(9, image.entry)           // AT_ENTRY
        entry(7, image.interpreted ? ELFImage.linkerBase : 0) // AT_BASE
        entry(24, 0)                    // AT_EHDRFLAGS
        entry(15, path)                 // AT_EXECPATH
        entry(18, 1502000)              // AT_OSRELDATE
        entry(19, 1)                    // AT_NCPUS
        entry(20, base + UInt64(pageSizes))
        entry(21, 8)                    // AT_PAGESIZESLEN in bytes
        entry(23, 3)                    // AT_STACKPROT (read/write)
        #if arch(arm64)
        entry(25, 3)                    // AT_HWCAP (FP, ASIMD)
        entry(26, 0)                    // AT_HWCAP2
        #endif
        entry(27, 0)                    // AT_BSDFLAGS
        entry(28, UInt64(argc))         // AT_ARGC
        entry(29, base + UInt64(argv))  // AT_ARGV
        entry(30, UInt64(envc))         // AT_ENVC
        entry(31, base + UInt64(envp))  // AT_ENVV
        entry(32, base + UInt64(ps))    // AT_PS_STRINGS
        entry(35, top)                  // AT_USRSTACKBASE
        entry(36, 2 * 1024 * 1024)      // AT_USRSTACKLIM
        entry(0, 0)                     // AT_NULL
        return base
    }
}
