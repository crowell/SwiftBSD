@main struct NativeMissCacheTests {
    static func main() {
        var cache = NativeMissCache()
        let file: [UInt8] = [255, 101, 120, 101]
        let other: [UInt8] = [255, 101, 120, 102]
        precondition(!cache.contains(1, file.span))
        cache.insert(1, file.span)
        precondition(cache.contains(1, file.span))
        precondition(!cache.contains(1, other.span))
        precondition(!cache.contains(1, file.span.extracting(0..<3)))
        // Parents differing by 2^32 share the same hash. A collision can
        // evict an old miss, never produce a false one or remove another.
        let directory = 1 + (1 << 32)
        precondition(!cache.contains(directory, file.span))
        cache.insert(directory, file.span)
        precondition(!cache.contains(1, file.span))
        cache.remove(1, file.span)
        precondition(cache.contains(directory, file.span))
        cache.remove(directory, file.span)
        precondition(!cache.contains(directory, file.span))
        let bytes = [UInt8](repeating: 255, count: 256)
        cache.insert(0, bytes.span.extracting(0..<255))
        precondition(cache.contains(0, bytes.span.extracting(0..<255)))
        for n in [0, 256] {
            cache.insert(0, bytes.span.extracting(0..<n))
            precondition(!cache.contains(0, bytes.span.extracting(0..<n)))
        }
        var listings = NativeListingCache()
        listings[1] = 5..<11
        listings[2] = 0..<0
        precondition(listings[1] == 5..<11 && listings[2] == 0..<0)
        listings[directory] = 7..<8
        precondition(listings[1] == nil)
        listings[1] = nil
        precondition(listings[directory] == 7..<8)
        listings[2] = nil
        precondition(listings[2] == nil && listings[directory] != nil)
        print("PASS native negative lookups, directory bounds, collisions and invalidation")
    }
}
