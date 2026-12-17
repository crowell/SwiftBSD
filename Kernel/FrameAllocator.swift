// Set bits denote frames with no owners. Keep
// all ownership metadata outside user memory and modify it on one CPU.
struct FrameAllocator {
    #if XFCE
    // 640 MiB from 0x48000000 up to the 256 MiB supervisor alias
    // immediately below the read-only base image at 0x80000000.
    static let capacity = 163840
    private var available = InlineArray<2560, UInt64>(repeating: .max)
    private var owners = InlineArray<163840, UInt8>(repeating: 0)
    #else
    static let capacity = 65536
    private var available = InlineArray<1024, UInt64>(repeating: .max)
    private var owners = InlineArray<65536, UInt8>(repeating: 0)
    #endif
    private var cursor = 0

    // One charge per mapping. Each owner after the first reserves a future
    // private frame, so ordinary allocations cannot exhaust a COW writer's
    // budget. A split releases one share immediately before taking a frame.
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
    // Each physical page has at most one owner per process, with 17 slots.
    mutating func retain(_ index: Int) {
        precondition(free > 0 && owners[index] > 0 && owners[index] < 17)
        owners[index] += 1
        free -= 1
    }

    func shared(_ index: Int) -> Bool { owners[index] > 1 }

    mutating func release(_ index: Int) {
        precondition(owners[index] > 0)
        owners[index] -= 1
        free += 1
        if owners[index] == 0 {
            available[index / 64] |= 1 << (index % 64)
        }
    }
}
