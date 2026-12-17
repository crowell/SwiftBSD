// FreeBSD kern_exec.c places eight longs on the stack for libc's SSP.
// Read all of them before the loader replaces the current address space.
struct StackCanary {
    fileprivate private(set) var words = InlineArray<8, UInt64>(repeating: 0)

    init?(using entropy: () -> UInt64) {
        for i in 0..<words.count {
            let word = entropy()
            guard word != 0 else { return nil } // cpu_random failure sentinel
            words[i] = word
        }
    }
}

// Copy argv then envp before replacing the old address space. Each appended
// string costs its bytes, a NUL and an eight-byte pointer on the stack.
struct ExecArguments {
    // Four pages less ps_strings, auxv, canary, one page size, argc and two
    // null pointers (32 + 640 + 64 + 8 + 24 bytes).
    // Charge the pointers against this budget without storing a second vector.
    fileprivate private(set) var storage = InlineArray<15616, UInt8>(repeating: 0)
    var capacity: Int { storage.count }
    fileprivate private(set) var used = 0
    fileprivate private(set) var argc = 0
    fileprivate private(set) var envc = 0
    private(set) var shellScript = false
    // nil omits AT_EXECPATH, zero reuses the verified argv[0]. Otherwise
    // the independent path follows the argument and environment strings.
    fileprivate var execPathSize: Int?

    mutating func append(_ bytes: Span<UInt8>, environment: Bool) -> Bool {
        guard execPathSize == nil, environment ? argc > 0 : envc == 0 else { return false }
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

    // Call after resolving the executable and rewriting any script arguments,
    // before replacing the old address space. argv[0] alone is caller-chosen.
    mutating func stageExecPath(_ path: Span<UInt8>) -> UInt64? {
        guard argc > 0 else { return 22 }
        execPathSize = nil
        if shellScript {
            execPathSize = 0 // stageScript installed the verified /bin/sh
            return nil
        }
        guard !path.isEmpty, path[0] == 47 else { return nil }
        guard path.count < 1024 else { return 63 } // MAXPATHLEN
        var same = path.count < used && storage[path.count] == 0
        for i in 0..<path.count {
            guard path[i] != 0 else { return 22 }
            if same && path[i] != storage[i] { same = false }
        }
        if same {
            execPathSize = 0
            return nil
        }
        guard path.count < storage.count - (argc + envc) * 8 - used else { return 7 }
        for i in 0..<path.count { storage[used + i] = path[i] }
        storage[used + path.count] = 0
        execPathSize = path.count + 1
        return nil
    }

    // FreeBSD sys/kern/imgact_shell.c treats the entire trimmed tail of the
    // first line as one optional argument. Only the packed /bin/sh is allowed.
    // Stage a replacement vector before discarding the old process image.
    mutating func stageScript(_ file: Span<UInt8>, path: Span<UInt8>) -> UInt64? {
        guard !shellScript else { return 8 } // ENOEXEC, no recursive scripts
        guard file.count >= 2, file[0] == 35, file[1] == 33 else { return nil }
        let limit = min(file.count, 4096)
        func blank(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 }
        func terminator(_ byte: UInt8) -> Bool { byte == 10 || byte == 0 }
        var i = 2
        while i < limit && blank(file[i]) { i += 1 }
        let start = i
        while i < limit && !blank(file[i]) && !terminator(file[i]) { i += 1 }
        guard i > start else { return 8 }
        guard i - start < 1024 else { return 63 } // ENAMETOOLONG
        let interpreter = file.extracting(start..<i)
        while i < limit && blank(file[i]) { i += 1 }
        let options = i
        while i < limit && !terminator(file[i]) { i += 1 }
        guard i < limit else { return 8 }
        while i > options && blank(file[i - 1]) { i -= 1 }
        let shell = "/bin/sh".utf8Span.span
        guard interpreter.count == shell.count else { return 2 } // ENOENT
        for j in 0..<shell.count where interpreter[j] != shell[j] { return 2 }
        guard path.count > 0 else { return 2 }

        var staged = ExecArguments()
        guard staged.append(interpreter, environment: false),
              options == i || staged.append(file.extracting(options..<i), environment: false),
              staged.append(path, environment: false) else { return 7 } // E2BIG
        // Replace argv[0], preserving all later arguments and the environment.
        var offset = 0
        for index in 0..<(argc + envc) {
            let begin = offset
            while storage[offset] != 0 { offset += 1 }
            if index > 0 && !staged.append(storage.span.extracting(begin..<offset), environment: index >= argc) {
                return 7
            }
            offset += 1
        }
        staged.shellScript = true
        self = staged
        return nil
    }

    fileprivate mutating func literal(_ value: StaticString, environment: Bool = false) -> Bool {
        value.withUTF8Buffer { buffer in
            // StaticString owns this buffer for the duration of the closure.
            let utf8 = unsafe buffer.span
            return append(utf8, environment: environment)
        }
    }
}

// FreeBSD crt1 receives a pointer to argc, followed by argv, envp and ELF
// auxv. The supplied buffer ends at the top of the fixed user stack.
enum InitialStack {
    private static let page = 4096
    private static let auxBytes = 40 * 16 // AT_COUNT slots, sys/sys/elf_common.h
    static let maximumBytes = 4 * page

    static func make(_ bytes: inout MutableSpan<UInt8>, base: UInt64, image: ELFImage, canary: StackCanary,
                     program: StaticString, argument: StaticString?, second: StaticString?) -> UInt64? {
        var arguments = ExecArguments()
        guard arguments.literal(program) else { return nil }
        if let argument, !arguments.literal(argument) { return nil }
        if let second, !arguments.literal(second) { return nil }
        guard arguments.literal("PATH=/bin:/usr/bin:/rescue", environment: true) else { return nil }
        guard arguments.literal("TERM=vt100", environment: true) else { return nil }
        // At boot the kernel supplies the executable path as argv[0].
        if arguments.storage[0] == 47 { arguments.execPathSize = 0 }
        return make(&bytes, base: base, image: image, canary: canary, arguments: arguments)
    }

    static func make(_ bytes: inout MutableSpan<UInt8>, base: UInt64, image: ELFImage, canary: StackCanary,
                     arguments: borrowing ExecArguments) -> UInt64? {
        guard bytes.count >= page, bytes.count <= maximumBytes, bytes.count % page == 0,
              base % UInt64(page) == 0, base <= UInt64.max - UInt64(bytes.count),
              arguments.argc > 0 else { return nil }
        let top = base + UInt64(bytes.count)
        let argc = arguments.argc
        let envc = arguments.envc
        let guardBytes = canary.words.count * 8
        let stringCount = arguments.used + (arguments.execPathSize ?? 0)
        let vectors = (argc + envc + 3) * 8 // argc, pointers, two terminators
        let ps = bytes.count - 32 // struct ps_strings, sys/sys/exec.h
        let required = vectors + auxBytes + 8 + guardBytes + stringCount
        guard required <= ps else { return nil }
        // Start on the highest page boundary with room for all initial data.
        // Leave the lower pages untouched and ps_strings fixed at top - 32.
        let startOffset = (ps - required) & ~(page - 1)
        let argv = startOffset + 8
        let envp = argv + (argc + 1) * 8
        var aux = envp + (envc + 1) * 8
        let pageSizes = aux + auxBytes
        let guardBase = pageSizes + 8
        let strings = guardBase + guardBytes

        func word(_ at: Int, _ value: UInt64) {
            for i in 0..<8 {
                bytes[at + i] = UInt8(truncatingIfNeeded: value >> (8 * i))
            }
        }

        word(startOffset, UInt64(argc))
        let path = base + UInt64(strings)
        var slot = argv
        var start = 0
        for i in 0..<stringCount {
            let byte = arguments.storage[i]
            bytes[strings + i] = byte
            if byte == 0, i < arguments.used {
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
        for i in 0..<canary.words.count { word(guardBase + i * 8, canary.words[i]) }

        // FreeBSD 15.2 sys/kern/imgact_elf.c, freebsd_copyout_auxargs.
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
        entry(7, image.interpreted || image.base == ELFImage.linkerBase ? ELFImage.linkerBase : 0) // AT_BASE
        entry(24, 0)                    // AT_EHDRFLAGS
        if let size = arguments.execPathSize {
            entry(15, size == 0 ? path : path + UInt64(arguments.used)) // AT_EXECPATH
        }
        entry(18, 1502000)              // AT_OSRELDATE
        entry(16, base + UInt64(guardBase)) // AT_CANARY
        entry(17, UInt64(guardBytes))   // AT_CANARYLEN
        entry(19, 1)                    // AT_NCPUS
        entry(20, base + UInt64(pageSizes))
        entry(21, 8)                    // AT_PAGESIZESLEN in bytes
        entry(23, 3)                    // AT_STACKPROT (read/write)
        #if arch(arm64)
        entry(25, 3)                    // AT_HWCAP (FP, ASIMD)
        entry(26, 0)                    // AT_HWCAP2
        #endif
        entry(27, 1)                    // AT_BSDFLAGS, ELF_BSDF_SIGFASTBLK
        entry(28, UInt64(argc))         // AT_ARGC
        entry(29, base + UInt64(argv))  // AT_ARGV
        entry(30, UInt64(envc))         // AT_ENVC
        entry(31, base + UInt64(envp))  // AT_ENVV
        entry(32, base + UInt64(ps))    // AT_PS_STRINGS
        entry(35, top)                  // AT_USRSTACKBASE
        entry(36, 2 * 1024 * 1024)      // AT_USRSTACKLIM
        entry(0, 0)                     // AT_NULL
        return base + UInt64(startOffset)
    }
}
