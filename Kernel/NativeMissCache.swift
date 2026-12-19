#if NATIVE_DISK
// FreeBSD programs repeatedly probe missing locale files, alternate shared
// library names and optional configuration. Remember misses on the exclusively
// mounted, serialized root. Call remove before changing a directory entry.
// A hash selects a slot only. Compare the entire parent and filename on hit.
struct NativeMissCache {
    private struct Slot {
        var parent = 0
        var length = 0
        var name = InlineArray<255, UInt8>(repeating: 0)

        func matches(_ directory: Int, _ component: Span<UInt8>) -> Bool {
            guard parent == directory, length == component.count else { return false }
            for i in 0..<length where component[i] != name[i] { return false }
            return true
        }
    }

    private var slots = InlineArray<1024, Slot>(repeating: Slot())

    private func index(_ parent: Int, _ name: Span<UInt8>) -> Int? {
        guard parent >= 0, !name.isEmpty, name.count <= 255 else { return nil }
        var hash = UInt32(truncatingIfNeeded: parent) ^ 2166136261
        for i in 0..<name.count {
            hash = (hash ^ UInt32(name[i])) &* 16777619
        }
        return Int(hash % UInt32(slots.count))
    }

    // Borrow the inline table in place. A nonmutating lookup can copy all
    // 272 KiB to the kernel stack before selecting a single slot.
    mutating func contains(_ parent: Int, _ name: Span<UInt8>) -> Bool {
        guard let i = index(parent, name) else { return false }
        return slots[i].matches(parent, name)
    }

    mutating func insert(_ parent: Int, _ name: Span<UInt8>) {
        guard let i = index(parent, name) else { return }
        slots[i].parent = parent
        slots[i].length = name.count
        for j in 0..<name.count { slots[i].name[j] = name[j] }
    }

    mutating func remove(_ parent: Int, _ name: Span<UInt8>) {
        guard let i = index(parent, name), slots[i].matches(parent, name) else { return }
        slots[i].length = 0
    }
}
#endif
