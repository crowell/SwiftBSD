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

        func build(_ first: StaticString?, _ second: StaticString?, at address: UInt64 = 0x7fff_f000) -> UInt64? {
            var span = bytes.mutableSpan
            return InitialStack.make(&span, base: address, image: image,
                              program: "/rescue/sh", argument: first, second: second)
        }
        func word(_ address: UInt64) -> UInt64 {
            let offset = Int(address - base)
            return bytes[offset..<(offset + 8)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }
        func string(_ address: UInt64) -> String {
            let bytes = bytes[Int(address - base)...]
            return String(decoding: bytes[..<bytes.firstIndex(of: 0)!], as: UTF8.self)
        }
        func check(_ first: StaticString?, _ second: StaticString?, _ expected: [String]) {
            let sp = build(first, second)!
            precondition(sp % 16 == 0 && word(sp) == expected.count)
            let argv = sp + 8
            for (index, value) in expected.enumerated() {
                precondition(string(word(argv + 8 * UInt64(index))) == value)
            }
            let envp = argv + 8 * UInt64(expected.count + 1)
            precondition(word(envp - 8) == 0 && string(word(envp)) == "PATH=/rescue")
            precondition(word(envp + 8) == 0)
            var aux = [UInt64: UInt64]()
            var p = envp + 16
            while word(p) != 0 {
                precondition(aux.updateValue(word(p + 8), forKey: word(p)) == nil)
                p += 16
            }
            precondition(word(p + 8) == 0)
            precondition(aux[3] == image.phdr && aux[4] == 56 && aux[5] == 1)
            precondition(aux[6] == 4096 && aux[7] == 0 && aux[9] == image.entry)
            precondition(aux[15] == word(argv) && aux[16] == nil && aux[17] == nil)
            precondition(aux[18] == 1502000 && aux[19] == 1 && aux[27] == 0)
            precondition(word(aux[20]!) == 4096 && aux[21] == 8)
            precondition(aux[28] == word(sp) && aux[29] == argv && aux[30] == 1 && aux[31] == envp)
            let ps = aux[32]!
            precondition(ps == base + 4096 - 32 && word(ps) == argv && word(ps + 8) == word(sp))
            precondition(word(ps + 16) == envp && word(ps + 24) == 1)
            precondition(aux[35] == base + 4096 && aux[36] == 2 * 1024 * 1024)
        }
        check("-c", "echo æ", ["/rescue/sh", "-c", "echo æ"])
        check("", nil, ["/rescue/sh", ""])
        check(nil, "test", ["/rescue/sh", "test"])
        check(nil, nil, ["/rescue/sh"])
        precondition(build("x\0y", nil) == nil)
        precondition(build(nil, nil, at: base + 8) == nil)
        precondition(build(nil, nil, at: UInt64.max - 4095) == nil)
        bytes.removeLast()
        precondition(build(nil, nil) == nil)
        print("FreeBSD initial stack tests passed")
    }
}
