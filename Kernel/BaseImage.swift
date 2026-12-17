// The optional immutable base image is produced by Tools/pack-base.py.
// All on-disk offsets and lengths are at most 32 bits. Widen to the kernel's
// 64-bit Int before arithmetic and check the relevant region before slicing.
private extension Span where Element == UInt8 {
    func baseWord(_ i: Int) -> Int {
        Int(self[i]) | Int(self[i + 1]) << 8 | Int(self[i + 2]) << 16 | Int(self[i + 3]) << 24
    }
}

enum BaseImage {
    static let root = 0
    private static let stride = 48

    struct Metadata {
        let mode, uid, gid, size, inode, links, mtime: UInt64
        let parent: Int
    }

    private struct Header {
        let count, table, strings: Int

        init?(_ image: Span<UInt8>) {
            guard image.count >= 24, image.count < 1 << 30,
                  image.baseWord(0) == 0x31464253, // SBF1
                  image.baseWord(4) == Int(Platform.machine),
                  image.baseWord(8) == image.count else { return nil }
            count = image.baseWord(12)
            table = image.baseWord(16)
            strings = image.baseWord(20)
            guard count > 0, table >= 24, table & 7 == 0,
                  strings == table + count * stride, strings < image.count else { return nil }
        }
    }

    private struct Entry {
        let metadata: Metadata
        let path, name, children, payload: Range<Int>
        var directory: Bool { metadata.mode & 0o170000 == 0o040000 }

        init?(_ image: Span<UInt8>, _ header: Header, _ index: Int) {
            guard index >= 0, index < header.count else { return nil }
            let i = header.table + index * stride
            let parent = image.baseWord(i)
            let inode = image.baseWord(i + 4)
            let mode = image.baseWord(i + 8)
            let links = image.baseWord(i + 20)
            let offset = image.baseWord(i + 28)
            let lengths = image.baseWord(i + 32)
            let length = lengths & 0xffff
            let component = lengths >> 16
            let start = image.baseWord(i + 36)
            let count = image.baseWord(i + 40)
            let size = image.baseWord(i + 44)
            guard inode >= 1024, inode < 1024 + header.count, mode <= 0xffff,
                  links > 0, links <= header.count + 1,
                  offset >= header.strings, length > 0, length < 1024,
                  offset + length <= image.count, image[offset] == 47,
                  component < length, component <= 255 else { return nil }
            path = offset..<(offset + length)
            name = (path.upperBound - component)..<path.upperBound
            if index == root {
                guard parent == root, length == 1, component == 0,
                      mode & 0o170000 == 0o040000 else { return nil }
            } else {
                guard parent < index, component > 0, image[name.lowerBound - 1] == 47 else { return nil }
                if image[name.lowerBound] == 46,
                   component == 1 || (component == 2 && image[name.lowerBound + 1] == 46) { return nil }
            }
            for j in path where image[j] == 0 || (j >= name.lowerBound && image[j] == 47) { return nil }
            switch mode & 0o170000 {
            case 0o040000:
                guard start > index, start + count <= header.count, links >= 2,
                      size >= 64, size <= 64 + count * 280 else { return nil }
                children = start..<(start + count)
                payload = 0..<0
            case 0o100000, 0o120000:
                guard start >= 24, start + size <= header.table, count == 0 else { return nil }
                children = 0..<0
                payload = start..<(start + size)
                if mode & 0o170000 == 0o120000 {
                    guard size > 0, size < 1024 else { return nil }
                    for j in payload where image[j] == 0 { return nil }
                } else if start & 4095 != 0 { return nil }
            default:
                return nil
            }
            metadata = Metadata(mode: UInt64(mode), uid: UInt64(image.baseWord(i + 12)),
                                gid: UInt64(image.baseWord(i + 16)), size: UInt64(size),
                                inode: UInt64(inode), links: UInt64(links),
                                mtime: UInt64(image.baseWord(i + 24)), parent: parent)
        }
    }

    static var active: Bool { stat(root) != nil }
    static var count: Int { Platform.withBase { Header($0)?.count ?? 0 } }

    static func stat(_ index: Int) -> Metadata? {
        Platform.withBase { image in
            guard let header = Header(image) else { return nil }
            return Entry(image, header, index)?.metadata
        }
    }

    static func path<T>(_ index: Int, _ body: (Span<UInt8>) -> T) -> T? {
        Platform.withBase { image in
            guard let header = Header(image), let entry = Entry(image, header, index) else { return nil }
            return body(image.extracting(entry.path))
        }
    }

    static func contents<T>(_ index: Int, _ body: (Span<UInt8>) -> T) -> T? {
        Platform.withBase { image in
            guard let header = Header(image), let entry = Entry(image, header, index),
                  !entry.directory else { return nil }
            return body(image.extracting(entry.payload))
        }
    }

    static func visit(_ dir: Int, _ body: (Span<UInt8>, Int) -> Bool) {
        Platform.withBase { image in
            guard let header = Header(image), let directory = Entry(image, header, dir) else { return }
            for child in directory.children {
                guard let entry = Entry(image, header, child), entry.metadata.parent == dir,
                      body(image.extracting(entry.name), child) else { return }
            }
        }
    }

    // The packer groups each directory's children together in bytewise name order.
    static func lookup(_ dir: Int, _ component: Span<UInt8>) -> Int? {
        guard component.count > 0, component.count <= 255 else { return nil }
        return Platform.withBase { image in
            guard let header = Header(image), let directory = Entry(image, header, dir) else { return nil }
            var low = directory.children.lowerBound
            var high = directory.children.upperBound
            while low < high {
                let mid = (low + high) / 2
                guard let entry = Entry(image, header, mid), entry.metadata.parent == dir else { return nil }
                let name = image.extracting(entry.name)
                var comparison = name.count - component.count
                for i in 0..<min(name.count, component.count) where name[i] != component[i] {
                    comparison = Int(name[i]) - Int(component[i])
                    break
                }
                if comparison == 0 { return mid }
                if comparison < 0 { low = mid + 1 } else { high = mid }
            }
            return nil
        }
    }
}
