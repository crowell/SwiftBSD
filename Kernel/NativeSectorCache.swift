#if NATIVE_DISK
// Read-through cache for a single, exclusively mounted UFS root. Directory
// walks read 512-byte records, while updates inspect a full filesystem block.
// Tag individual sectors so both paths can reuse the same bytes. The device
// still receives every write and flush, in order. No dirty data lives here.
// A read borrows the static cache in place. With a copyable value the
// embedded compiler can snapshot all 2 MiB even for a single sector.
struct NativeSectorCache: ~Copyable {
    private var tags = InlineArray<4096, UInt64>(repeating: 0)
    private var bytes = InlineArray<2097152, UInt8>(repeating: 0)
    private(set) var bufferBytes: UInt64 = 0

    private static func index(_ sector: UInt64) -> Int {
        // Mix in the cylinder group for alike offsets in different groups.
        Int((sector ^ (sector >> 12)) & 4095)
    }

    // Zero is the invalid tag. The last possible sector must have a
    // representable successor to allow the exclusive end of the request.
    private func valid(_ sector: UInt64, _ count: Int) -> Bool {
        count > 0 && count <= 131072 && count % 512 == 0 &&
            sector <= UInt64.max - UInt64(count / 512)
    }

    func read(_ sector: UInt64, into output: inout MutableSpan<UInt8>) -> Bool {
        guard valid(sector, output.count) else { return false }
        for n in 0..<(output.count / 512) {
            let address = sector + UInt64(n)
            if tags[Self.index(address)] != address + 1 { return false }
        }
        let source = bytes.span.bytes
        var target = output.mutableBytes
        for n in 0..<(target.byteCount / 512) {
            let base = Self.index(sector + UInt64(n)) * 512
            for i in stride(from: 0, to: 512, by: 16) {
                let word = source.load(fromByteOffset: base + i, as: UInt128.self)
                target.storeBytes(of: word, toByteOffset: n * 512 + i, as: UInt128.self)
            }
        }
        return true
    }

    mutating func insert(_ sector: UInt64, _ input: Span<UInt8>) {
        guard valid(sector, input.count) else { return }
        let source = input.bytes
        var buffer = bytes.mutableSpan
        var target = buffer.mutableBytes
        for n in 0..<(input.count / 512) {
            let address = sector + UInt64(n)
            let slot = Self.index(address)
            let base = slot * 512
            for i in stride(from: 0, to: 512, by: 16) {
                let word = source.load(fromByteOffset: n * 512 + i, as: UInt128.self)
                target.storeBytes(of: word, toByteOffset: base + i, as: UInt128.self)
            }
            if tags[slot] == 0 { bufferBytes += 512 }
            tags[slot] = address + 1
        }
    }

    mutating func invalidate(_ sector: UInt64, count: Int) {
        guard valid(sector, count) else { return }
        for n in 0..<(count / 512) {
            let address = sector + UInt64(n)
            let slot = Self.index(address)
            if tags[slot] == address + 1 {
                tags[slot] = 0
                bufferBytes -= 512
            }
        }
    }
}
#endif
