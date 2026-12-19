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

    // Sparse reservations sit above the physical banks and below the
    // supervisor aliases. Multiple runtimes can reserve multi-GiB ranges.
    // Keep virtual ownership independent of the backing page table pool.
    static let sparseStart: UInt64 = 8 << 30
    static let sparseEnd: UInt64 = 72 << 30
    // The following 4 GiB are for ordinary anonymous allocations. The
    // backing tables are independent of the sparse reservation budget.
    static let extendedStart = sparseEnd
    static let extendedEnd = extendedStart + (4 << 30)
    private var nextExtended = extendedStart
    private var reservations = InlineArray<16, Range<UInt64>?>(repeating: nil)

    mutating func reserveSparse(_ length: UInt64, flags: UInt64) -> UInt64? {
        let options = flags & 0x00ff_ffff, shift = flags >> 24
        guard options == 0x1002 || options == 0x1000, shift <= 1 || (12...63).contains(shift),
              length > 0, length <= Self.sparseEnd - Self.sparseStart else { return nil }
        let size = (length + 4095) & ~4095
        let mask = shift <= 1 ? 4095 : (UInt64(1) << shift) - 1
        var start = (Self.sparseStart + mask) & ~mask
        var vacant: Int?
        // Jump to the end of each collision. There are at most 16.
        while start <= Self.sparseEnd - size {
            var next = start
            for i in 0..<reservations.count {
                guard let used = reservations[i] else { vacant = i; continue }
                if start < used.upperBound && start + size > used.lowerBound { next = max(next, used.upperBound) }
            }
            if next == start {
                guard let vacant else { return nil }
                reservations[vacant] = start..<(start + size)
                return start
            }
            start = (next + mask) & ~mask
        }
        return nil
    }

    func sparseRange(_ address: UInt64, _ length: UInt64) -> Range<UInt64>? {
        guard address >= Self.sparseStart, address < Self.sparseEnd, address & 4095 == 0,
              length > 0, length <= Self.sparseEnd - address else { return nil }
        let limit = (address + length + 4095) & ~4095
        for i in 0..<reservations.count {
            if let entry = reservations[i], entry.contains(address), limit <= entry.upperBound {
                return address..<limit
            }
        }
        return nil
    }

    mutating func releaseSparse(_ range: Range<UInt64>) -> Bool {
        for i in 0..<reservations.count {
            guard let old = reservations[i], old.contains(range.lowerBound),
                  range.upperBound <= old.upperBound else { continue }
            if old.lowerBound == range.lowerBound {
                reservations[i] = range.upperBound == old.upperBound ? nil : range.upperBound..<old.upperBound
            } else {
                if range.upperBound < old.upperBound {
                    var slot = 0
                    while slot < reservations.count && reservations[slot] != nil { slot += 1 }
                    guard slot < reservations.count else { return false }
                    reservations[slot] = range.upperBound..<old.upperBound
                }
                reservations[i] = old.lowerBound..<range.lowerBound
            }
            return true
        }
        return false
    }
    #elseif XFCE
    static let highStart: UInt64 = 0x0a20_0000
    static let upperBound: UInt64 = 0x1000_0000
    #elseif NATIVE_DISK
    // Keep the kernel, firmware handoff, and device mappings outside
    // both user arenas. The console can allocate a contiguous 384 MiB.
    static let highStart: UInt64 = 0x1800_0000
    static let upperBound: UInt64 = 0x3000_0000
    #else
    static let upperBound: UInt64 = 0x0700_0000
    #endif
    private var next = lowerBound
    private(set) var error: UInt64 = 0

    mutating func allocate(hint: UInt64, length: UInt64, protection: UInt64,
                           flags: UInt64, descriptor: UInt64, offset: UInt64,
                           extended: Bool = false, stack: Bool = false) -> UInt64? {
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
        #if XFCE && PACKAGES
        let lower = extended ? Self.extendedStart : Self.lowerBound
        let upper = extended ? Self.extendedEnd : Self.upperBound
        let cursor = extended ? nextExtended : next
        let maximum: UInt64 = extended ? 63 : 26
        #else
        let lower = Self.lowerBound, upper = Self.upperBound, cursor = next
        let maximum: UInt64 = 26
        #endif
        guard shift <= 1 || (12...maximum).contains(shift) else { return nil }
        let pageMask: UInt64 = 4095
        let mask = shift <= 1 ? pageMask : (UInt64(1) << shift) - 1
        if exclusive && hint & mask != 0 { return nil }
        error = 12 // ENOMEM
        guard length <= upper - lower else { return nil }
        let size = (length + pageMask) & ~pageMask
        let last = upper - size
        // libthr hints successively lower stack bases beneath the main
        // thread. Its first hints can land in the reserved trampoline gap.
        // Search down from the nearest usable address without moving the
        // next-fit cursor used by heaps and libraries. Hints are advisory.
        if stack && !exclusive && !extended && hint >= lower {
            #if XFCE || NATIVE_DISK
            let ceiling = hint < Self.highStart ? UserSpace.trampoline : 0
            #else
            let ceiling = upper
            #endif
            if ceiling >= lower + size {
                var start = min(hint, ceiling - size) & ~mask
                while start >= lower {
                    var end = start + size
                    while end > start && !UserSpace.occupied(end - 4096) { end -= 4096 }
                    if end == start { error = 0; return start }
                    // The occupied page is the highest possible end of
                    // the next candidate interval.
                    let limit = end - 4096
                    if limit < lower + size { break }
                    start = (limit - size) & ~mask
                }
            }
        }
        func find(from first: UInt64, through limit: UInt64) -> UInt64? {
            var start = (first + mask) & ~mask
            while start <= limit {
                #if XFCE || NATIVE_DISK
                if start < Self.highStart && start + size > UserSpace.trampoline {
                    start = (Self.highStart + mask) & ~mask
                    continue
                }
                #endif
                var page = start
                #if XFCE && PACKAGES
                if extended {
                    page = UserSpace.firstExtendedMapping(start, start + size)
                } else {
                    while page < start + size && !UserSpace.occupied(page) { page += 4096 }
                }
                #else
                while page < start + size && !UserSpace.occupied(page) { page += 4096 }
                #endif
                if page == start + size { return start }
                // Every start up to and including the occupied page fails.
                start = (page + 4096 + mask) & ~mask
            }
            return nil
        }
        let start: UInt64
        if exclusive {
            guard hint >= lower, hint <= last else { return nil }
            guard find(from: hint, through: hint) != nil else { error = 22; return nil }
            start = hint
        } else {
            let first = hint >= lower && hint <= last ? hint : cursor
            guard let found = find(from: first, through: last) ??
                    find(from: lower, through: min(first - 1, last)) else { return nil }
            start = found
        }
        error = 0
        #if XFCE && PACKAGES
        if extended { nextExtended = start + size; return start }
        #endif
        next = start + size
        return start
    }
}
