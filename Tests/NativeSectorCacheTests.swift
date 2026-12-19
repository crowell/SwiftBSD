@main
enum SectorCacheTests {
    // Use static storage just as the installed kernel does.
    nonisolated(unsafe) private static var cache = NativeSectorCache()

    static func main() {
        var data = InlineArray<131072, UInt8>(repeating: 0)
        for i in 0..<data.count { data[i] = UInt8(truncatingIfNeeded: i / 512 + i) }
        var sector = InlineArray<512, UInt8>(repeating: 0)
        var one = sector.mutableSpan
        precondition(unsafe !cache.read(0, into: &one))
        unsafe cache.insert(0, data.span)
        precondition(unsafe cache.bufferBytes == 131072)
        var output = InlineArray<131072, UInt8>(repeating: 0)
        var whole = output.mutableSpan
        precondition(unsafe cache.read(0, into: &whole))
        for i in 0..<whole.count { precondition(whole[i] == data[i]) }
        // Directory block and single-sector views must agree.
        for n in 0..<256 {
            precondition(unsafe cache.read(UInt64(n), into: &one))
            for i in 0..<512 { precondition(one[i] == data[n * 512 + i]) }
        }
        unsafe cache.invalidate(99, count: 1024)
        precondition(unsafe cache.bufferBytes == 131072 - 1024)
        precondition(unsafe !cache.read(0, into: &whole))
        for n in 98...101 {
            let hit = unsafe cache.read(UInt64(n), into: &one)
            precondition(hit == (n == 98 || n == 101))
        }
        // Same cache slot with distinct sector tags. Invalidating one
        // address must never invalidate or return data from its alias.
        unsafe cache.insert(4097, data.span.extracting(512..<1024))
        precondition(unsafe !cache.read(0, into: &one))
        unsafe cache.invalidate(0, count: 512)
        precondition(unsafe cache.bufferBytes == 131072 - 1024)
        precondition(unsafe cache.read(4097, into: &one) && one[0] == 1)
        unsafe cache.insert(UInt64.max, data.span)
        precondition(unsafe !cache.read(.max, into: &one))
        var short = output.mutableSpan._consumingExtracting(0..<511)
        precondition(unsafe !cache.read(4097, into: &short))
        // Byte spans from partial filesystem buffers may be unaligned.
        unsafe cache.insert(4095, data.span.extracting(1..<1025))
        var unaligned = output.mutableSpan._consumingExtracting(1..<1025)
        precondition(unsafe cache.read(4095, into: &unaligned))
        for i in 0..<1024 { precondition(unaligned[i] == data[i + 1]) }
        precondition(unsafe !cache.read(UInt64.max - 1, into: &unaligned))
        print("UFS root sector cache checks passed")
    }
}
