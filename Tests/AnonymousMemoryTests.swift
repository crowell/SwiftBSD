@main
struct AnonymousMemoryTests {
    static func main() {
        var arena = AnonymousMemory()
        func map(_ bytes: UInt64, hint: UInt64 = 0, prot: UInt64 = 3,
                 flags: UInt64 = 0x1002, fd: UInt64 = .max, offset: UInt64 = 0) -> UInt64? {
            arena.allocate(hint: hint, length: bytes, protection: prot,
                           flags: flags, descriptor: fd, offset: offset)
        }

        precondition(map(0) == nil)
        precondition(map(.max) == nil)
        precondition(map(4096, fd: 0) == nil)
        precondition(map(4096, offset: 1) == nil)
        for prot: UInt64 in [2, 4, 5, 7, .max] {
            precondition(map(4096, prot: prot) == nil)
        }
        for flags: UInt64 in [0x2, 0x1001, 0x1003, 0x1012, 0x5002, 0x0b00_1002,
                              0x1b00_1002, 0xff00_1002, .max] {
            precondition(map(4096, flags: flags) == nil)
        }
        precondition(map(1, hint: .max, prot: 0, fd: 0xffff_ffff) == 0x0200_0000)
        precondition(map(4097, prot: 1, flags: 0x0c00_1002) == 0x0200_1000)
        precondition(map(1, flags: 0x0100_1002) == 0x0200_3000)
        precondition(map(1, flags: 0x1500_1002) == 0x0220_0000)
        precondition(map(1, hint: 0x0220_0000, flags: 0x5012) == nil)
        precondition(map(1, hint: 0x0220_1001, flags: 0x5012) == nil)
        precondition(map(1, hint: .max, flags: 0x5012) == nil)
        precondition(map(4096, hint: 0x0220_1000, flags: 0x5012) == 0x0220_1000)
        precondition(map(1, flags: 0x1a00_1002) == 0x0400_0000)
        precondition(map(0x0300_0000) == nil)
        precondition(map(0x02ff_f000) == 0x0400_1000)
        precondition(map(1) == nil)
        print("Anonymous memory tests passed")
    }
}
