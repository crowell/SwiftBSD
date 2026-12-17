// Per-process virtual address reservations for FreeBSD mmap(2). The caller
// supplies zeroed pages and enforces protection. Unmapped space stays retired.
struct AnonymousMemory {
    static let lowerBound: UInt64 = 0x0200_0000
    static let upperBound: UInt64 = 0x0700_0000
    private var next = lowerBound

    mutating func allocate(hint: UInt64, length: UInt64, protection: UInt64,
                           flags: UInt64, descriptor: UInt64, offset: UInt64) -> UInt64? {
        // sys/sys/mman.h. Accept PROT_NONE, R and RW. AArch64 cannot grant
        // write-only access, and anonymous mappings must never be executable.
        guard protection == 0 || protection == 1 || protection == 3,
              descriptor == 0xffff_ffff || descriptor == .max, offset == 0,
              length > 0, length <= Self.upperBound - next else { return nil }

        let options = flags & ~0xff00_0000
        let anonymous: UInt64 = 0x1002 // MAP_ANON | MAP_PRIVATE
        let exclusive = options == (anonymous | 0x4010) // MAP_FIXED | MAP_EXCL
        guard options == anonymous || exclusive else { return nil }

        // MAP_ALIGNED(n) specifies log2(bytes). MAP_ALIGNED_SUPER (1) is
        // advisory. This machine uses 4 KiB pages throughout the arena.
        let shift = flags >> 24
        guard shift <= 1 || (12...26).contains(shift) else { return nil }
        let pageMask: UInt64 = 4095
        let mask = shift <= 1 ? pageMask : (UInt64(1) << shift) - 1
        let size = (length + pageMask) & ~pageMask
        // Non-fixed hints are advisory. Allow jemalloc's exclusive extension
        // only if the entire range is fresh, without replacing any mapping.
        let start = exclusive ? hint : (next + mask) & ~mask
        guard start >= next, start & mask == 0,
              start <= Self.upperBound - size else { return nil }
        next = start + size
        return start
    }
}
