// Read-only image made by Tools/pack-world.py. All integers are little-endian
// UInt32 values. The decoder widens them before adding offsets on LP64.
private extension Span where Element == UInt8 {
    func worldWord(_ i: Int) -> Int {
        Int(self[i]) | Int(self[i + 1]) << 8 | Int(self[i + 2]) << 16 | Int(self[i + 3]) << 24
    }
}

enum World {
    private static let header = 16
    private static let stride = 108 // path length, offset, size, 96 bytes of path

    private static func fileCount(_ image: Span<UInt8>) -> Int {
        guard image.count >= header, image.count <= 20 << 20,
              image.worldWord(0) == 0x31444253, // SBD1
              image.worldWord(4) == Int(Platform.machine),
              image.worldWord(12) == image.count else { return 0 }
        let n = image.worldWord(8)
        guard n <= 128, header + n * stride <= image.count else { return 0 }
        return n
    }

    static var count: Int { Platform.withWorld { fileCount($0) } }

    private struct Entry {
        let path: Range<Int>
        let contents: Range<Int>

        init?(_ image: Span<UInt8>, index: Int, count: Int) {
            guard index >= 0, index < count else { return nil }
            let i = header + index * stride
            let length = image.worldWord(i)
            let start = image.worldWord(i + 4)
            let size = image.worldWord(i + 8)
            guard length > 1, length <= 96, image[i + 12] == 47,
                  start >= header + count * stride, start & 4095 == 0,
                  size > 0, start + size <= image.count else { return nil }
            path = (i + 12)..<(i + 12 + length)
            for j in path where image[j] == 0 { return nil }
            contents = start..<(start + size)
        }
    }

    // Indices are stable for this boot. Paths are absolute, without a NUL.
    static func withEntry<T>(_ index: Int, _ body: (Span<UInt8>, Span<UInt8>) -> T) -> T? {
        Platform.withWorld { image in
            guard let item = Entry(image, index: index, count: fileCount(image)) else { return nil }
            return body(image.extracting(item.path), image.extracting(item.contents))
        }
    }

    static func withFile<T>(_ path: Span<UInt8>, _ body: (Span<UInt8>) -> T) -> T? {
        Platform.withWorld { image in
            let n = fileCount(image)
            search: for index in 0..<n {
                guard let item = Entry(image, index: index, count: n) else { return nil }
                guard path.count == item.path.count else { continue }
                for j in 0..<path.count where path[j] != image[item.path.lowerBound + j] {
                    continue search
                }
                return body(image.extracting(item.contents))
            }
            return nil
        }
    }

    static func withFile<T>(_ path: String, _ body: (Span<UInt8>) -> T) -> T? {
        #if FULL_BASE
        // Only kernel-owned absolute paths for init, the interpreter and
        // /bin/sh enter here. The filesystem resolves user paths.
        let bytes = path.utf8Span.span
        var node = BaseImage.root
        var start = 1
        while start < bytes.count {
            var end = start
            while end < bytes.count && bytes[end] != 47 { end += 1 }
            guard let child = BaseImage.lookup(node, bytes.extracting(start..<end)) else { return nil }
            node = child
            start = end + 1
        }
        return BaseImage.contents(node, body)
        #else
        return withFile(path.utf8Span.span, body)
        #endif
    }
}

#if NATIVE_ROOT
extension World {
    static func loadNative(_ image: inout MutableSpan<UInt8>,
                           _ load: (Span<UInt8>, inout MutableSpan<UInt8>) -> Bool) -> UInt64 {
        let count = fileCount(image.span)
        guard count > 0 else { return 2 }
        var path = InlineArray<96, UInt8>(repeating: 0)
        for index in 0..<count {
            guard let item = Entry(image.span, index: index, count: count) else { return 2 }
            for i in 0..<item.path.count { path[i] = image[item.path.lowerBound + i] }
            let name = path.span.extracting(0..<item.path.count)
            var slot = image._mutatingExtracting(item.contents)
            // The compact namespace flattens this release symlink.
            if name.equals("/etc/termcap") {
                if !load("/usr/share/misc/termcap".utf8Span.span, &slot) { return UInt64(100 + index) }
            } else if !load(name, &slot) { return UInt64(100 + index) }
        }
        return 0
    }
}
#endif
