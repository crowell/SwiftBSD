@main
struct InitialStackTests {
    static func main() {
        // One minimal PT_LOAD containing the ELF header and entry.
        var elf = [UInt8](repeating: 0, count: 128)
        func store(_ at: Int, _ value: UInt64) {
            for i in 0..<8 { elf[at + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        store(0, 0x0901_0102_464c_457f)
        store(16, 0x0000_0001_00b7_0002)
        store(24, 0x200078)
        store(32, 64)
        store(52, 0x0001_0038_0040)
        store(64, 0x0000_0005_0000_0001)
        store(80, 0x200000)
        store(96, 128)
        store(104, 128)
        let image = ELFImage.parse(elf.span)!
        let top: UInt64 = 0x8000_0000
        var bytes = [UInt8](repeating: 0xaa, count: 4096)
        var base: UInt64 { top - UInt64(bytes.count) }
        func region(_ pages: Int) { bytes = [UInt8](repeating: 0xaa, count: pages * 4096) }
        let firstWord: UInt64 = 0x9182_7364_5546_3728
        var nextWord = firstWord
        let canary = StackCanary {
            defer { nextWord += 1 }
            return nextWord
        }!
        precondition(nextWord == firstWord + 8)
        for failure in 0..<8 {
            var position = 0
            let failed = StackCanary {
                defer { position += 1 }
                return position == failure ? 0 : 1
            }
            precondition(failed == nil && position == failure + 1)
        }

        func build(_ first: StaticString?, _ second: StaticString?, at address: UInt64? = nil) -> UInt64? {
            let lower = address ?? base
            var span = bytes.mutableSpan
            return InitialStack.make(&span, base: lower, image: image, canary: canary,
                                     program: "/rescue/sh", argument: first, second: second)
        }
        func build(_ arguments: borrowing ExecArguments) -> UInt64? {
            let lower = base
            var span = bytes.mutableSpan
            return InitialStack.make(&span, base: lower, image: image, canary: canary, arguments: arguments)
        }
        func word(_ address: UInt64) -> UInt64 {
            let offset = Int(address - base)
            return bytes[offset..<(offset + 8)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        func string(_ address: UInt64) -> String {
            let bytes = bytes[Int(address - base)...]
            return String(decoding: bytes[..<bytes.firstIndex(of: 0)!], as: UTF8.self)
        }
        func check(_ sp: UInt64, _ expected: [String], env: [String] = ["PATH=/bin:/usr/bin:/rescue", "TERM=vt100"],
                   path: String? = nil, pages: Int = 1) {
            precondition(sp == top - UInt64(pages * 4096) && sp % 4096 == 0 && word(sp) == expected.count)
            precondition(bytes.prefix(Int(sp - base)).allSatisfy { $0 == 0xaa })
            let argv = sp + 8
            for (index, value) in expected.enumerated() {
                precondition(string(word(argv + 8 * UInt64(index))) == value)
            }
            let envp = argv + 8 * UInt64(expected.count + 1)
            precondition(word(envp - 8) == 0)
            for (index, value) in env.enumerated() {
                precondition(string(word(envp + 8 * UInt64(index))) == value)
            }
            var aux = [UInt64: UInt64]()
            var p = envp + 8 * UInt64(env.count + 1)
            precondition(word(p - 8) == 0)
            while word(p) != 0 {
                precondition(aux.updateValue(word(p + 8), forKey: word(p)) == nil)
                p += 16
            }
            precondition(word(p + 8) == 0)
            precondition(aux[3] == image.phdr && aux[4] == 56 && aux[5] == 1)
            precondition(aux[6] == 4096 && aux[7] == 0 && aux[9] == image.entry)
            if let path {
                precondition(string(aux[15]!) == path)
                precondition((aux[15] == word(argv)) == (path == expected[0]))
            } else {
                precondition(aux[15] == nil)
            }
            let guardBase = aux[16]!
            precondition(guardBase & 7 == 0 && aux[17] == 64)
            precondition(guardBase >= aux[20]! + 8 && guardBase + 64 <= word(argv))
            for i in UInt64(0)..<8 { precondition(word(guardBase + i * 8) == firstWord + i) }
            precondition(aux[18] == 1502000 && aux[19] == 1 && aux[27] == 0)
            precondition(word(aux[20]!) == 4096 && aux[21] == 8)
            precondition(aux[28] == word(sp) && aux[29] == argv && aux[30] == UInt64(env.count) && aux[31] == envp)
            let ps = aux[32]!
            precondition(ps == top - 32 && word(ps) == argv && word(ps + 8) == word(sp))
            precondition(word(ps + 16) == envp && word(ps + 24) == env.count)
            precondition(aux[35] == top && aux[36] == 2 * 1024 * 1024)
        }
        check(build("-c", "echo æ")!, ["/rescue/sh", "-c", "echo æ"], path: "/rescue/sh")
        check(build("", nil)!, ["/rescue/sh", ""], path: "/rescue/sh")
        check(build(nil, "test")!, ["/rescue/sh", "test"], path: "/rescue/sh")
        check(build(nil, nil)!, ["/rescue/sh"], path: "/rescue/sh")

        let empty = [UInt8]()
        var args = ExecArguments()
        precondition(build(args) == nil)
        precondition(!args.append(empty.span, environment: true))
        let argv = ["/rescue/echo", "", "æ"] + (1...20).map { String($0) }
        let env = ["PATH=/bin:/usr/bin:/rescue", "", "TERM=vt100"]
        for value in argv {
            precondition(args.append(Array(value.utf8).span, environment: false))
        }
        precondition(!args.append([1, 2, 0, 3].span, environment: true))
        for value in env {
            precondition(args.append(Array(value.utf8).span, environment: true))
        }
        precondition(!args.append(empty.span, environment: false))
        check(build(args)!, argv, env: env)

        var resolved = args
        for path in ["/rescue/echo", "/rescue", "/rescue/echo.more", "/bin/echo", "./echo"] {
            precondition(resolved.stageExecPath(Array(path.utf8).span) == nil)
            check(build(resolved)!, argv, env: env, path: path.hasPrefix("/") ? path : nil)
        }
        precondition(resolved.stageExecPath(Array("/bin\0bad".utf8).span) == 22)
        precondition(resolved.stageExecPath([UInt8](repeating: 47, count: 1024).span) == 63)

        // FreeBSD replaces the caller's argv[0] with the interpreter,
        // optional unsplit argument, then the actual execve path.
        func stage(_ line: String, _ arguments: inout ExecArguments, path: String = "/etc/rc") -> UInt64? {
            let bytes = Array(path.utf8)
            return arguments.stageScript(Array(line.utf8).span, path: bytes.span) ?? arguments.stageExecPath(bytes.span)
        }
        let tail = Array(argv.dropFirst())
        var script = args
        precondition(script.stageScript(elf.span, path: Array("/bin/elf".utf8).span) == nil)
        precondition(!script.shellScript)
        check(build(script)!, argv, env: env)
        precondition(stage("#! \t/bin/sh\t -e  -x\t \nexit 0\n", &script) == nil)
        precondition(script.shellScript)
        precondition(stage("#!/bin/sh\n", &script) == 8) // no script interpreter recursion
        check(build(script)!, ["/bin/sh", "-e  -x", "/etc/rc"] + tail, env: env, path: "/bin/sh")
        script = args
        precondition(stage("#!/bin/sh \t\n", &script, path: "./relative") == nil)
        check(build(script)!, ["/bin/sh", "./relative"] + tail, env: env, path: "/bin/sh")
        script = args
        precondition(stage("#!/bin/sh -\0ignored", &script) == nil)
        check(build(script)!, ["/bin/sh", "-", "/etc/rc"] + tail, env: env, path: "/bin/sh")
        let boundary = "#!/bin/sh" + String(repeating: " ", count: 4095 - 9)
        script = args
        precondition(stage(boundary + "\n", &script) == nil)
        check(build(script)!, ["/bin/sh", "/etc/rc"] + tail, env: env, path: "/bin/sh")
        script = args
        for line in ["#!", "#!\t \n", "#!/bin/sh", boundary + " \n"] {
            precondition(stage(line, &script) == 8)
        }
        precondition(stage("#!" + String(repeating: "x", count: 1024) + "\n", &script) == 63)
        precondition(stage("#!/tmp/sh\n", &script) == 2)
        precondition(stage("#!/bin/shx\n", &script) == 2)
        precondition(stage("#!/bin/sh\r\n", &script) == 2)
        precondition(!script.shellScript)
        check(build(script)!, argv, env: env)
        let option = String(repeating: "x", count: 3392)
        precondition(stage("#!/bin/sh " + option + "\n", &script) == nil)
        let old = bytes
        precondition(build(script) == nil && bytes == old) // one page is too small
        region(4)
        check(build(script)!, ["/bin/sh", option, "/etc/rc"] + tail, env: env, path: "/bin/sh", pages: 2)

        // Check exact fits and one-byte overflows at each page boundary.
        precondition(InitialStack.maximumBytes == 16384)
        for pages in 1...4 {
            var exact = ExecArguments()
            let payload = String(repeating: "a", count: pages * 4096 - 768 - 9)
            precondition(exact.append(Array(payload.utf8).span, environment: false))
            region(pages)
            check(build(exact)!, [payload], env: [], pages: pages)
            precondition(bytes[bytes.count - 33] == 0) // last NUL adjacent to ps_strings
            region(4)
            check(build(exact)!, [payload], env: [], pages: pages)
            var larger = ExecArguments()
            let extra = payload + "x"
            let fits = larger.append(Array(extra.utf8).span, environment: false)
            if pages == 4 {
                precondition(!fits && !exact.append(empty.span, environment: true))
            } else {
                precondition(fits)
                region(pages)
                precondition(build(larger) == nil && bytes.allSatisfy { $0 == 0xaa })
                region(4)
                check(build(larger)!, [extra], env: [], pages: pages + 1)
            }
        }

        // rcorder receives a long vector of short service paths plus envp.
        var services = ExecArguments()
        let paths = ["/sbin/rcorder"] + (1...480).map { "/etc/rc.d/service-\($0)" }
        for value in paths { precondition(services.append(Array(value.utf8).span, environment: false)) }
        for value in env { precondition(services.append(Array(value.utf8).span, environment: true)) }
        precondition(services.stageExecPath(Array(paths[0].utf8).span) == nil)
        region(4)
        check(build(services)!, paths, env: env, path: paths[0], pages: 4)

        // Script expansion adds the interpreter and optional argument. The
        // original vector must survive an E2BIG from the staged replacement.
        let trailing = [String](repeating: String(repeating: "x", count: 3800), count: 4)
        let rewritten = ["/bin/sh", "-e", "/etc/rc"] + trailing
        let budget = 15616 - rewritten.reduce(0) { $0 + $1.utf8.count + 9 }
        for extra in 0...1 {
            var vector = ExecArguments()
            let original = ["/etc/rc"] + trailing
            let variable = "K=" + String(repeating: "v", count: budget - 11 + extra)
            for value in original { precondition(vector.append(Array(value.utf8).span, environment: false)) }
            precondition(vector.append(Array(variable.utf8).span, environment: true))
            let error = stage("#!/bin/sh -e\n", &vector)
            if extra == 0 {
                precondition(error == nil && vector.shellScript)
                check(build(vector)!, rewritten, env: [variable], path: "/bin/sh", pages: 4)
            } else {
                precondition(error == 7 && !vector.shellScript)
                check(build(vector)!, original, env: [variable], pages: 4)
            }
        }

        // At ARG_MAX the same path still fits, but a distinct one does not.
        var exact = ExecArguments()
        let command = "/bin/sh"
        let tailArg = String(repeating: "x", count: 15591)
        precondition(exact.append(Array(command.utf8).span, environment: false))
        precondition(exact.append(Array(tailArg.utf8).span, environment: false))
        precondition(exact.stageExecPath(Array("/bin/ps".utf8).span) == 7)
        precondition(exact.stageExecPath(Array(command.utf8).span) == nil)
        check(build(exact)!, [command, tailArg], env: [], path: command, pages: 4)

        // Each empty string still needs a pointer and a terminator.
        var many = ExecArguments()
        for _ in 0..<1735 {
            precondition(many.append(empty.span, environment: false))
        }
        precondition(!many.append(empty.span, environment: false))
        precondition(stage("#!/bin/sh\n", &many) == 7)
        precondition(!many.shellScript)
        check(build(many)!, [String](repeating: "", count: 1735), env: [], pages: 4)

        region(4)
        check(build(nil, nil)!, ["/rescue/sh"], path: "/rescue/sh")
        precondition(build("x\0y", nil) == nil)
        precondition(build(nil, nil, at: base + 8) == nil)
        precondition(build(nil, nil, at: UInt64.max - 16383) == nil)
        for size in [0, 1, 4095, 4097, 8191, 8193, 12289, 16383, 16385, 20480] {
            bytes = [UInt8](repeating: 0xaa, count: size)
            precondition(build(nil, nil) == nil && bytes.allSatisfy { $0 == 0xaa })
        }
        print("FreeBSD initial stack tests passed")
    }
}
