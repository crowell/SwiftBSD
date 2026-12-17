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
        let base: UInt64 = 0x7fff_f000
        var bytes = [UInt8](repeating: 0xaa, count: 4096)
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

        func build(_ first: StaticString?, _ second: StaticString?, at address: UInt64 = 0x7fff_f000) -> UInt64? {
            var span = bytes.mutableSpan
            return InitialStack.make(&span, base: address, image: image, canary: canary,
                                     program: "/rescue/sh", argument: first, second: second)
        }
        func build(_ arguments: borrowing ExecArguments) -> UInt64? {
            var span = bytes.mutableSpan
            return InitialStack.make(&span, base: base, image: image, canary: canary, arguments: arguments)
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
                   path: String? = nil) {
            precondition(sp % 16 == 0 && word(sp) == expected.count)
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
            precondition(ps == base + 4096 - 32 && word(ps) == argv && word(ps + 8) == word(sp))
            precondition(word(ps + 16) == envp && word(ps + 24) == env.count)
            precondition(aux[35] == base + 4096 && aux[36] == 2 * 1024 * 1024)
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
        precondition(stage("#!/bin/sh " + String(repeating: "x", count: 3392) + "\n", &script) == 7)
        precondition(!script.shellScript)
        check(build(script)!, argv, env: env)

        // One argument, no environment, last NUL directly below ps_strings.
        var full = ExecArguments()
        let payload = [UInt8](repeating: 120, count: 3319)
        precondition(!full.append((payload + [120]).span, environment: false))
        precondition(full.append(payload.span, environment: false))
        precondition(!full.append(empty.span, environment: true))
        precondition(full.stageExecPath(Array("/bin/sh".utf8).span) == 7)
        check(build(full)!, [String(decoding: payload, as: UTF8.self)], env: [])
        precondition(bytes[4096 - 33] == 0)

        // At ARG_MAX the same path still fits, but a distinct one does not.
        var exact = ExecArguments()
        let command = "/bin/sh"
        let tailArg = String(repeating: "x", count: 3303)
        precondition(exact.append(Array(command.utf8).span, environment: false))
        precondition(exact.append(Array(tailArg.utf8).span, environment: false))
        precondition(exact.stageExecPath(Array("/bin/ps".utf8).span) == 7)
        precondition(exact.stageExecPath(Array(command.utf8).span) == nil)
        check(build(exact)!, [command, tailArg], env: [], path: command)

        // Each empty string still needs a pointer and a terminator.
        var many = ExecArguments()
        for _ in 0..<369 {
            precondition(many.append(empty.span, environment: false))
        }
        precondition(!many.append(empty.span, environment: false))
        precondition(stage("#!/bin/sh\n", &many) == 7)
        precondition(!many.shellScript)
        check(build(many)!, [String](repeating: "", count: 369), env: [])

        precondition(build("x\0y", nil) == nil)
        precondition(build(nil, nil, at: base + 8) == nil)
        precondition(build(nil, nil, at: UInt64.max - 4095) == nil)
        bytes.removeLast()
        precondition(build(nil, nil) == nil)
        print("FreeBSD initial stack tests passed")
    }
}
