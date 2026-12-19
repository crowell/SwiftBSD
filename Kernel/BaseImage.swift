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
        #if NATIVE_DISK
        // Native vnode snapshots can report allocation in 512-byte units.
        // The boot manifest itself contains logical lengths only.
        var allocatedBlocks: UInt64?
        var atime: UInt64 = 0
        var atimeNanos: UInt64 = 0
        var mtimeNanos: UInt64 = 0
        #endif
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

    #if NETWORK && NATIVE_DISK && !XFCE
    // Only overlay the installer's exact resolver template. A customized
    // image keeps its own file, and the immutable boot bytes stay untouched.
    private static func usesLease(_ image: Span<UInt8>, _ entry: Entry) -> Bool {
        NetworkAddress.dns != 0x0a00_0203 && entry.metadata.mode & 0o170000 == 0o100000 &&
            image.extracting(entry.path).equals("/etc/resolv.conf") &&
            image.extracting(entry.payload).equals("nameserver 10.0.2.3\n")
    }
    #endif

    static func stat(_ index: Int) -> Metadata? {
        #if NATIVE_DISK
        if NativeFiles.owns(index) { return NativeFiles.stat(index) }
        #endif
        return Platform.withBase { image in
            guard let header = Header(image), let entry = Entry(image, header, index) else { return nil }
            #if NETWORK && NATIVE_DISK && !XFCE
            if usesLease(image, entry) {
                let m = entry.metadata
                return Metadata(mode: m.mode, uid: m.uid, gid: m.gid,
                                size: NetworkAddress.resolver { UInt64($0.count) },
                                inode: m.inode, links: m.links, mtime: m.mtime, parent: m.parent)
            }
            #endif
            return entry.metadata
        }
    }

    static func path<T>(_ index: Int, _ body: (Span<UInt8>) -> T) -> T? {
        #if NATIVE_DISK
        if NativeFiles.owns(index) { return NativeFiles.path(index, body) }
        #endif
        return Platform.withBase { image in
            guard let header = Header(image), let entry = Entry(image, header, index) else { return nil }
            return body(image.extracting(entry.path))
        }
    }

    static func contents<T>(_ index: Int, _ body: (Span<UInt8>) -> T) -> T? {
        #if NATIVE_DISK
        if NativeFiles.owns(index) { return NativeFiles.contents(index, body) }
        #endif
        return Platform.withBase { image in
            guard let header = Header(image), let entry = Entry(image, header, index),
                  !entry.directory else { return nil }
            #if NETWORK && NATIVE_DISK && !XFCE
            if usesLease(image, entry) { return NetworkAddress.resolver(body) }
            #endif
            return body(image.extracting(entry.payload))
        }
    }

    // A boot-CPU snapshot for bounded AP pread. The image is populated once
    // at boot and no syscall can replace these physical bytes. Workers use
    // the validated payload range without touching mutable inode tables.
    struct WorkerPayload {
        let offset: Int
        let count: Int
    }

    static func workerPayload(_ index: Int) -> WorkerPayload? {
        #if FULL_BASE && !NATIVE_DISK
        return Platform.withBase { image in
            guard let header = Header(image), let entry = Entry(image, header, index),
                  entry.metadata.mode & 0o170000 == 0o100000 else { return nil }
            return WorkerPayload(offset: entry.payload.lowerBound, count: entry.payload.count)
        }
        #else
        return nil
        #endif
    }

    static func workerContents<T>(_ payload: WorkerPayload, _ body: (Span<UInt8>) -> T) -> T? {
        #if FULL_BASE && !NATIVE_DISK
        return Platform.withBase { image in
            guard payload.offset >= 0, payload.count >= 0, payload.offset <= image.count,
                  payload.count <= image.count - payload.offset else { return nil }
            return body(image.extracting(payload.offset..<(payload.offset + payload.count)))
        }
        #else
        return nil
        #endif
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

#if NATIVE_ROOT && FULL_BASE
extension BaseImage {
    // The linked manifest contains only the prefix (site configuration
    // and symlinks) and suffix (inodes and path strings) of the image.
    // The middle consists of page-aligned slots for the installed files.
    static func populate(_ manifest: Span<UInt8>, _ image: inout MutableSpan<UInt8>,
                         separateLocal: Bool = false,
                         _ load: (Span<UInt8>, inout MutableSpan<UInt8>) -> Bool) -> UInt64 {
        guard manifest.count >= 28 else { return 2 }
        let cut = manifest.baseWord(0), table = manifest.baseWord(20)
        guard cut >= 24, cut & 4095 == 0, cut <= table, table < image.count,
              manifest.count == 4 + cut + image.count - table else { return 2 }
        image.update(repeating: 0)
        for i in 0..<cut { image[i] = manifest[i + 4] }
        for i in table..<image.count { image[i] = manifest[4 + cut + i - table] }
        guard let header = Header(image.span) else { return 2 }
        var path = InlineArray<1024, UInt8>(repeating: 0)
        let localPrefix = "/usr/local/"
        let bootPrefix = "/boot/swiftbsd-local/"
        let prefix = localPrefix.utf8Span.span
        let immutable = bootPrefix.utf8Span.span
        for index in 0..<header.count {
            guard let item = Entry(image.span, header, index) else { return 2 }
            if item.metadata.mode & 0o170000 != 0o100000 || item.payload.isEmpty ||
                item.payload.lowerBound < cut || item.metadata.inode != UInt64(index + 1024) { continue }
            // Resolve the immutable tree before borrowing the file's
            // destination. A failed load must never fall back to a package
            // replacement with a different length.
            var redirect = separateLocal
            if item.path.count <= prefix.count { redirect = false }
            if redirect {
                for i in 0..<prefix.count where image[item.path.lowerBound + i] != prefix[i] {
                    redirect = false
                    break
                }
            }
            let skip = redirect ? prefix.count : 0
            let start = redirect ? immutable.count : 0
            let length = start + item.path.count - skip
            guard length < path.count else { return 2 }
            for i in 0..<start { path[i] = immutable[i] }
            for i in start..<length { path[i] = image[item.path.lowerBound + skip + i - start] }
            var slot = image._mutatingExtracting(item.payload)
            if !load(path.span.extracting(0..<length), &slot) { return UInt64(100 + index) }
        }
        return 0
    }

    static func nativeSize(_ manifest: Span<UInt8>) -> Int {
        manifest.count >= 28 ? manifest.baseWord(12) : 0
    }
}
#endif
