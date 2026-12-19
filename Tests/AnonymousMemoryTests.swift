import Synchronization

// Only the active process's mapped pages matter to the placement algorithm.
enum UserSpace {
    private static let pages = Mutex(Set<UInt64>())

    static func occupied(_ address: UInt64) -> Bool {
        precondition(address & 4095 == 0 && address >= AnonymousMemory.lowerBound &&
                     address < AnonymousMemory.upperBound)
        return pages.withLock { $0.contains(address) }
    }

    static func mark(_ address: UInt64, _ size: UInt64, mapped: Bool) {
        pages.withLock { entries in
            var va = address
            while va < address + size {
                if mapped { precondition(entries.insert(va).inserted) }
                else { entries.remove(va) }
                va += 4096
            }
        }
    }
}

@main
struct AnonymousMemoryTests {
    static func main() {
        var arena = AnonymousMemory()
        func map(_ bytes: UInt64, hint: UInt64 = 0, prot: UInt64 = 3,
                 flags: UInt64 = 0x1002, fd: UInt64 = .max, offset: UInt64 = 0,
                 stack: Bool = false) -> UInt64? {
            guard let start = arena.allocate(hint: hint, length: bytes, protection: prot,
                                             flags: flags, descriptor: fd, offset: offset,
                                             stack: stack) else { return nil }
            precondition(arena.error == 0)
            UserSpace.mark(start, bytes, mapped: true)
            return start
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
        precondition(map(1) == 0x0200_4000) // wrap into alignment gap

        let base = AnonymousMemory.lowerBound
        let size = AnonymousMemory.upperBound - base
        UserSpace.mark(base, size, mapped: false)
        arena = AnonymousMemory()
        // libthr allocates 2 MiB plus the low guard page. A hint in the
        // reserved main stack area is advisory, and a live guard or stack
        // must remain mapped when placement falls back below it.
        let top = AnonymousMemory.upperBound
        let length: UInt64 = 0x201000
        precondition(map(length, hint: 0x7dfe000, stack: true) == top - length)
        precondition(map(length, hint: 0x7bfd000, stack: true) == top - 2 * length)
        precondition(map(1) == base)
        let requested = base + 0x300000
        precondition(map(length, hint: requested, stack: true) == requested)
        precondition(map(8192, hint: requested, flags: 0x1000_1002, stack: true) == requested - 65536)
        precondition(map(1, hint: base, stack: true) == base + 4096)
        UserSpace.mark(base, size, mapped: false)
        arena = AnonymousMemory()
        precondition(map(4096, prot: 1, flags: 0x2000) == nil && arena.error == 22)
        precondition(map(4096, prot: 0, flags: 0x2002) == nil)
        precondition(map(4096, prot: 0, flags: 0x22000) == nil)
        precondition(map(4096, prot: 0, flags: 0x2000, fd: 1) == nil)
        precondition(map(4096, prot: 0, flags: 0x2000, offset: 1) == nil)
        precondition(map(size + 1, flags: 0x1000) == nil && arena.error == 12)
        precondition(map(size, prot: 0, flags: 0x2000) == base)
        precondition(map(1) == nil && arena.error == 12)

        // An interval across the next-fit cursor can be used in its entirety.
        let hole = base + 0x0040_0000
        UserSpace.mark(hole, 8192, mapped: false)
        precondition(map(8193) == nil && arena.error == 12)
        precondition(map(8192, hint: hole + 4096, flags: 0x5012) == nil && arena.error == 22)
        precondition(map(1, hint: hole, prot: 0, flags: 0x6010) == hole)
        precondition(map(1, hint: hole, flags: 0x5012) == nil)
        UserSpace.mark(hole, 1, mapped: false)
        precondition(map(8192, flags: 0x1500_1002) == hole)
        for _ in 0..<4 {
            UserSpace.mark(hole, 8192, mapped: false)
            precondition(map(4097, flags: 0x1000) == hole)
        }
        UserSpace.mark(base, size, mapped: false)
        precondition(map(size) == base)

        // The supervisor alias retains execute provenance across PROT_NONE.
        // Neither marker is valid in hardware, and the fork bit is independent.
        precondition(UserPage.guardEntry != UserPage.inaccessible)
        precondition((UserPage.guardEntry | UserPage.inaccessible) & 3 == 0)
        for extra in [UInt64(0), UserPage.zeroOnFork] {
            let data = extra | 0x1800_0003
            let text = data | UserPage.executable
            for prot in UInt64(0)...7 {
                precondition(UserPage.allows(prot, alias: data) == [0, 1, 3].contains(prot))
                precondition(UserPage.allows(prot, alias: text) == [0, 1, 5].contains(prot))
            }
        }
        print("Anonymous memory tests passed")
    }
}
