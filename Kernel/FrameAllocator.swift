// Set bits denote frames with no owners. Keep
// all ownership metadata outside user memory and modify it on one CPU.
struct FrameAllocator {
    #if XFCE && PACKAGES
    // Allow for transient allocation of both old and new catalogue
    // buffers during realloc while the desktop stays resident.
    static let capacity = 196608
    private var available = InlineArray<3072, UInt64>(repeating: .max)
    typealias Owners = InlineArray<196608, UInt8>
    #elseif XFCE
    // 640 MiB ending at the ARM64 supervisor alias or the x86 base image.
    static let capacity = 163840
    private var available = InlineArray<2560, UInt64>(repeating: .max)
    typealias Owners = InlineArray<163840, UInt8>
    #else
    static let capacity = 65536
    private var available = InlineArray<1024, UInt64>(repeating: .max)
    typealias Owners = InlineArray<65536, UInt8>
    #endif
    private var owners = Owners(repeating: 0)
    private var cursor = 0

    // Each potentially writable owner reserves a future private frame.
    // A split releases one share immediately before taking a frame.
    // Immutable text can only be read or executed and costs one frame
    // across all owners. ProcessCapacity bounds the count to 32.
    private static let text: UInt8 = 0x80
    private(set) var free = capacity

    // Untouched anonymous pages read from one permanent zero page outside
    // the pool. Each mapping still commits a full private frame.
    private(set) var deferred = 0

    mutating func reserveZero() {
        precondition(free > 0)
        deferred += 1
        free -= 1
    }

    mutating func releaseZero() {
        precondition(deferred > 0)
        deferred -= 1
        free += 1
    }

    mutating func take() -> Int? {
        guard free != 0 else { return nil }
        while available[cursor] == 0 { cursor = (cursor + 1) % available.count }
        let bit = available[cursor].trailingZeroBitCount
        let index = cursor * 64 + bit
        available[cursor] &= ~(1 << bit)
        owners[index] = 1
        free -= 1
        return index
    }

    // Clone preflights the complete child's budget before retaining pages.
    // Each physical page has at most one owner per process.
    mutating func retain(_ index: Int) {
        precondition(free > 0 && owners[index] > 0 && owners[index] < ProcessCapacity.count)
        owners[index] += 1
        free -= 1
    }

    mutating func retainText(_ index: Int) {
        let count = owners[index] & ~Self.text
        precondition(count > 0 && count < ProcessCapacity.count)
        precondition(count == 1 || owners[index] & Self.text != 0)
        owners[index] = Self.text | (count + 1)
    }

    func shared(_ index: Int) -> Bool { owners[index] > 1 }

    mutating func release(_ index: Int) {
        precondition(owners[index] > 0)
        if owners[index] & Self.text != 0 {
            let count = owners[index] & ~Self.text
            precondition(count >= 2)
            owners[index] = count == 2 ? 1 : owners[index] - 1
            return
        }
        owners[index] -= 1
        free += 1
        if owners[index] == 0 {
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
        return i
    }

    static func release(_ index: Int, leaf: UInt64) {
        precondition(used > 0 && leaf != 0 && owner(index) == leaf)
        unsafe owners[index] = 0
        unsafe count -= 1
    }
}
