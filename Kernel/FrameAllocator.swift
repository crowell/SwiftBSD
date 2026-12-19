// Set bits denote frames with no owners. Keep
// ownership updates under the directory writer or the frame pool ticket.
struct FrameAllocator {
    #if (XFCE && PACKAGES) || NATIVE_DISK
    static var sharedLimit: UInt64 { UInt64(capacity) * 4096 }
    #else
    static let sharedLimit: UInt64 = 8 << 20
    #endif

    #if XFCE && PACKAGES
    // One to three verified GiB above the PCI hole plus 768 MiB below.
    // The single boot CPU sets the bank count before activating any user
    // page tables. Frame indices and physical addresses then stay stable.
    nonisolated(unsafe) private static var banks = 1
    static var highCount: Int { unsafe banks * 262144 }
    static var capacity: Int { highCount + 196608 }
    private var available = InlineArray<15360, UInt64>(repeating: .max)
    typealias Owners = InlineArray<983040, UInt8>

    mutating func configure(upperGiB: UInt64) {
        precondition((1...3).contains(upperGiB) && free == Self.capacity && deferred == 0)
        unsafe Self.banks = Int(upperGiB)
        free = Self.capacity
    }
    #elseif XFCE
    // 640 MiB ending at the ARM64 supervisor alias or the x86 base image.
    static let capacity = 163840
    private var available = InlineArray<2560, UInt64>(repeating: .max)
    typealias Owners = InlineArray<163840, UInt8>
    #elseif NATIVE_DISK
    // 576 MiB below the page tables, 512 MiB after the login image
    // and optional EFI reservations on either side of the PCI hole.
    // Ignore all bitmap words beyond the actual reservation.
    static var capacity: Int { 147456 + highCount }
    static var highCount: Int { 131072 + Int(unsafe BootIdentity.extraFrames + BootIdentity.highFrames) }
    private var available = InlineArray<12544, UInt64>(repeating: .max)
    typealias Owners = InlineArray<802816, UInt8>
    #else
    static let capacity = 65536
    private var available = InlineArray<1024, UInt64>(repeating: .max)
    typealias Owners = InlineArray<65536, UInt8>
    #endif
    private var owners = Owners(repeating: 0)
    // Count a private frame once even when several processes mlock the
    // same read-only page. A pinned object owns one reference regardless
    // of how many external mappings it backs.
    private var pins = Owners(repeating: 0)
    private var cursor = 0

    // Physical residency differs from the allocation budget below. Fork
    // credits and deferred zero pages have no frame in the bitmap yet.
    struct Usage {
        var resident = 0
        var wired = 0
        // A frame contributes once while two or more VM owners share it.
        var shared = 0
    }
    private(set) var usage = Usage()

    // Each potentially writable owner reserves a future private frame.
    // A split releases one share immediately before taking a frame.
    // Read-only file snapshots cost one frame across all owners. Write
    // access first requires a separate frame or exclusive ownership.
    // ProcessCapacity bounds the count to 64.
    private static let readOnly: UInt8 = 0x80
    private(set) var free = capacity

    // Untouched anonymous pages read from one permanent zero page outside
    // the pool. Each mapping still commits a full private frame.
    private(set) var deferred = 0

    // vm.max_user_wired is measured in pages. The default follows the
    // four-fifths policy in FreeBSD vm_pageout.c after memory discovery.
    private var wireOverride: UInt64?
    var maxUserWired: UInt64 {
        get { wireOverride ?? UInt64(Self.capacity) * 4 / 5 }
        set { wireOverride = newValue }
    }
    var wireUpperBound: UInt64 = 0

    mutating func reserveZero(_ count: Int = 1) {
        precondition(count > 0 && count <= free)
        deferred += count
        free -= count
    }

    mutating func releaseZero() {
        precondition(deferred > 0)
        deferred -= 1
        free += 1
    }

    mutating func take(pinned: Bool = false) -> Int? {
        guard free != 0 else { return nil }
        while available[cursor] == 0 { cursor = (cursor + 1) % (Self.capacity / 64) }
        let bit = available[cursor].trailingZeroBitCount
        let index = cursor * 64 + bit
        available[cursor] &= ~(1 << bit)
        owners[index] = 1
        free -= 1
        usage.resident += 1
        if pinned { pin(index) }
        return index
    }

    mutating func pin(_ index: Int) {
        precondition(pins[index] < owners[index] & ~Self.readOnly)
        if pins[index] == 0 { usage.wired += 1 }
        pins[index] += 1
    }

    mutating func unpin(_ index: Int) {
        precondition(pins[index] != 0)
        pins[index] -= 1
        if pins[index] == 0 { usage.wired -= 1 }
    }

    // Page tables and temporary file buffers borrow aligned runs of RAM.
    // Check both residency and uncommitted credits before touching a bit.
    func runAvailable(first: Int, count: Int) -> Bool {
        precondition(first >= 0 && first % 64 == 0 && count > 0 &&
                     count % 64 == 0 && first + count <= Self.capacity)
        guard free >= count else { return false }
        for i in (first / 64)..<((first + count) / 64) where available[i] != .max { return false }
        return true
    }

    mutating func reserveRun(first: Int, count: Int) -> Bool {
        guard runAvailable(first: first, count: count) else { return false }
        for i in (first / 64)..<((first + count) / 64) { available[i] = 0 }
        free -= count
        usage.resident += count
        usage.wired += count
        return true
    }

    mutating func releaseRun(first: Int, count: Int) {
        precondition(first >= 0 && first % 64 == 0 && count > 0 &&
                     count % 64 == 0 && first + count <= Self.capacity)
        for i in (first / 64)..<((first + count) / 64) {
            precondition(available[i] == 0)
            available[i] = .max
        }
        free += count
        usage.resident -= count
        usage.wired -= count
    }

    // Each bitmap word covers 64 frames. The caller supplies a single
    // contiguous supervisor mapping, excluding gaps between RAM banks.
    mutating func reserveBuffer(count: Int, in bank: Range<Int>) -> Int? {
        precondition(count > 0 && count % 64 == 0 && bank.lowerBound >= 0 &&
                     bank.upperBound <= Self.capacity && bank.lowerBound % 64 == 0)
        guard count <= free && count <= bank.count else { return nil }
        var first = bank.lowerBound / 64
        for word in first..<(bank.upperBound / 64) {
            if available[word] != .max { first = word + 1; continue }
            if word + 1 - first == count / 64 {
                return reserveRun(first: first * 64, count: count) ? first * 64 : nil
            }
        }
        return nil
    }

    // Clone preflights the complete child's budget before retaining pages.
    // Each physical page has at most one owner per process.
    mutating func retain(_ index: Int) {
        precondition(free > 0 && owners[index] > 0 && owners[index] < ProcessCapacity.count)
        if owners[index] == 1 { usage.shared += 1 }
        owners[index] += 1
        free -= 1
    }

    mutating func seal(_ index: Int) {
        precondition(owners[index] == 1)
        owners[index] |= Self.readOnly
    }

    func sealed(_ index: Int) -> Bool { owners[index] & Self.readOnly != 0 }

    mutating func unseal(_ index: Int) {
        precondition(owners[index] == Self.readOnly | 1)
        owners[index] = 1
    }

    mutating func retainReadOnly(_ index: Int) {
        let count = owners[index] & ~Self.readOnly
        precondition(count > 0 && count < ProcessCapacity.count)
        precondition(count == 1 || owners[index] & Self.readOnly != 0)
        if count == 1 { usage.shared += 1 }
        owners[index] = Self.readOnly | (count + 1)
    }

    func shared(_ index: Int) -> Bool { owners[index] & ~Self.readOnly > 1 }

    // A worker can edit a private frame without a COW split only when it
    // has one owner and is not sealed as a read-only snapshot.
    func exclusiveWritable(_ index: Int) -> Bool { owners[index] == 1 }

    mutating func release(_ index: Int, pinned: Bool = false) {
        precondition(owners[index] > 0)
        if pinned { unpin(index) }
        if owners[index] & ~Self.readOnly == 2 { usage.shared -= 1 }
        if sealed(index) {
            if shared(index) {
                owners[index] -= 1
                return
            }
            unseal(index)
        }
        owners[index] -= 1
        free += 1
        if owners[index] == 0 {
            precondition(pins[index] == 0)
            usage.resident -= 1
            available[index / 64] |= 1 << (index % 64)
        }
    }
}

// A dedicated 14 MiB memory disk. Reserve the first 8 KiB for the
// disk label as swaponsomething() does. A page has exactly one owner,
// identified by its kernel leaf address. No user pointer or device
// contents ever select a mapping. Only VM operations mutate this table.
enum SwapDevice {
    static let id: UInt64 = 42
    static let blocks = 3584
    static let usable = blocks - 2

    nonisolated(unsafe) private static var owners = InlineArray<3584, UInt64>(repeating: 0)
    nonisolated(unsafe) private static var cursor = 2
    nonisolated(unsafe) private static var enabled = false
    nonisolated(unsafe) private static var count = 0
    // Boot-lifetime transfer counts survive swapoff. Discarding a slot
    // during unmap or MADV_FREE never reads its contents back.
    nonisolated(unsafe) private static var reads: UInt64 = 0
    nonisolated(unsafe) private static var writes: UInt64 = 0
    static var pagesIn: UInt64 { unsafe reads }
    static var pagesOut: UInt64 { unsafe writes }
    static var active: Bool { unsafe enabled }
    static var used: Int { unsafe count }
    static var remaining: Int { active ? usable - used : 0 }

    static func enable(_ on: Bool) {
        precondition(used == 0)
        unsafe enabled = on
    }

    static func owner(_ index: Int) -> UInt64 { unsafe owners[index] }

    static func take(_ leaf: UInt64) -> Int {
        precondition(remaining > 0 && leaf != 0)
        var i = unsafe cursor
        while owner(i) != 0 { i = i + 1 < blocks ? i + 1 : 2 }
        unsafe owners[i] = leaf
        unsafe cursor = i + 1 < blocks ? i + 1 : 2
        unsafe count += 1
        unsafe writes &+= 1
        return i
    }

    static func release(_ index: Int, leaf: UInt64, pagedIn: Bool = false) {
        precondition(used > 0 && leaf != 0 && owner(index) == leaf)
        unsafe owners[index] = 0
        unsafe count -= 1
        if pagedIn { unsafe reads &+= 1 }
    }
}
