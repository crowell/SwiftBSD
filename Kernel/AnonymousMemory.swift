// Software bits in the leaf descriptors. Invalid user entries distinguish
// an inaccessible mapping with backing from an empty MAP_GUARD reservation.
// In the kernel-only alias the same bits describe the backing frame.
enum UserPage {
    #if arch(x86_64)
    static let inaccessible: UInt64 = 1 << 9
    #else
    static let inaccessible: UInt64 = 1 << 55
    #endif
    static let guardEntry = inaccessible << 1
    static let zeroOnFork = inaccessible
    static let executable = guardEntry

    static func allows(_ protection: UInt64, alias: UInt64) -> Bool {
        switch protection {
        case 0, 1: return true
        case 3: return alias & executable == 0
        case 5: return alias & executable != 0
        default: return false
        }
    }
}

// Next-fit placement for FreeBSD mmap(2). Scan the active page table rather
// than maintaining a second allocation bitmap that could diverge on fork.
struct AnonymousMemory {
    static let lowerBound: UInt64 = 0x0200_0000
    #if XFCE && PACKAGES
    // Keep the kernel, bootstrap and MMIO gap supervisor-only. On amd64
    // the physical frame pool has a separate direct map above 4 GiB.
    static let highStart: UInt64 = 0x1800_0000
    static let upperBound: UInt64 = 0x4000_0000
    #elseif XFCE
    static let highStart: UInt64 = 0x0a20_0000
    static let upperBound: UInt64 = 0x1000_0000
    #else
    static let upperBound: UInt64 = 0x0700_0000
    #endif
    private var next = lowerBound
    private(set) var error: UInt64 = 0

    mutating func allocate(hint: UInt64, length: UInt64, protection: UInt64,
                           flags: UInt64, descriptor: UInt64, offset: UInt64) -> UInt64? {
        error = 22 // EINVAL
        guard UserPage.allows(protection, alias: 0),
              descriptor == 0xffff_ffff || descriptor == .max, offset == 0,
              length > 0 else { return nil }

        let options = flags & 0x00ff_ffff
        let exclusive = options & 0x4010 == 0x4010 // MAP_FIXED | MAP_EXCL
        switch exclusive ? options & ~0x4010 : options {
        case 0x1000, 0x1002: break // MAP_ANON defaults to private
        case 0x2000 where protection == 0: break // MAP_GUARD
        default: return nil
        }

        // MAP_ALIGNED(n) specifies log2(bytes). MAP_ALIGNED_SUPER (1) is
        // advisory. This machine uses 4 KiB pages throughout the arena.
        let shift = flags >> 24
        guard shift <= 1 || (12...26).contains(shift) else { return nil }
        let pageMask: UInt64 = 4095
        let mask = shift <= 1 ? pageMask : (UInt64(1) << shift) - 1
        if exclusive && hint & mask != 0 { return nil }
        error = 12 // ENOMEM
        guard length <= Self.upperBound - Self.lowerBound else { return nil }
        let size = (length + pageMask) & ~pageMask
        let last = Self.upperBound - size
        func find(from first: UInt64, through limit: UInt64) -> UInt64? {
            var start = (first + mask) & ~mask
            while start <= limit {
                #if XFCE
                if start < Self.highStart && start + size > UserSpace.trampoline {
                    start = (Self.highStart + mask) & ~mask
                    continue
                }
                #endif
                var page = start
                while page < start + size && !UserSpace.occupied(page) { page += 4096 }
                if page == start + size { return start }
                // Every start up to and including the occupied page fails.
                start = (page + 4096 + mask) & ~mask
            }
            return nil
        }
        let start: UInt64
        if exclusive {
            guard hint >= Self.lowerBound, hint <= last else { return nil }
            guard find(from: hint, through: hint) != nil else { error = 22; return nil }
            start = hint
        } else {
            let first = hint >= Self.lowerBound && hint <= last ? hint : next
            guard let found = find(from: first, through: last) ??
                    find(from: Self.lowerBound, through: min(first - 1, last)) else { return nil }
            start = found
        }
        error = 0
        next = start + size
        return start
    }
}
