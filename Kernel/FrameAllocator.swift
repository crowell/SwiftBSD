// 256 MiB of physical frames, tracked independently from any process. Bits
// set in the bitmap denote free pages. Never store links in user memory.
struct FrameAllocator {
    static let capacity = 65536
    private var available = InlineArray<1024, UInt64>(repeating: .max)
    private var cursor = 0
    private(set) var free = capacity

    mutating func take() -> Int? {
        guard free != 0 else { return nil }
        while available[cursor] == 0 { cursor = (cursor + 1) % available.count }
        let bit = available[cursor].trailingZeroBitCount
        available[cursor] &= ~(1 << bit)
        free -= 1
        return cursor * 64 + bit
    }

    mutating func release(_ index: Int) {
        precondition(index >= 0 && index < Self.capacity)
        let word = index / 64
        let bit: UInt64 = 1 << (index % 64)
        precondition(available[word] & bit == 0)
        available[word] |= bit
        free += 1
    }
}
