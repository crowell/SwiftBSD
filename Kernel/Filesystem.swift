// FreeBSD 15.2 LP64 ABI. Encode fields explicitly, including zero padding,
// without copying Swift object representations across the user boundary.
private extension MutableSpan where Element == UInt8 {
    mutating func put(_ offset: Int, _ value: UInt64, width: Int = 8) {
        for i in 0..<width {
            self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i))
        }
    }
}

struct Filesystem {
    private static let motd = "Welcome to SwiftBSD.\n"
    private static let closeOnExec: UInt32 = 0x0010_0000

    // All names are at most seven bytes. Every dirent fits in 32 bytes.
    // The rescue commands are hard links to one immutable multicall ELF.
    private enum Node: UInt64 {
        case root = 2, etc, rescue, motd, binary, console

        var entries: Int {
            switch self {
            case .root: 4
            case .etc: 3
            case .rescue: 8
            default: 0
            }
        }

        // Use each literal in place so the kernel handles only borrowed text.
        @inline(__always)
        func entry<T>(_ index: Int, _ body: (String, Node) -> T) -> T {
            if index == 0 { return body(".", self) }
            if index == 1 { return body("..", .root) }
            switch self {
            case .root:
                if index == 2 { return body("etc", .etc) }
                return body("rescue", .rescue)
            case .etc: return body("motd", .motd)
            case .rescue:
                switch index {
                case 2: return body("cat", .binary)
                case 3: return body("echo", .binary)
                case 4: return body("ls", .binary)
                case 5: return body("pwd", .binary)
                case 6: return body("sh", .binary)
                default: return body("test", .binary)
                }
            default: preconditionFailure()
            }
        }

        var mode: UInt64 {
            switch self {
            case .binary: 0o100555
            case .motd: 0o100444
            case .console: 0o020666
            default: 0o040555
            }
        }

        var size: UInt64 {
            switch self {
            case .motd: UInt64(Filesystem.motd.utf8Span.span.count)
            case .binary: Platform.withRescue { UInt64($0.count) }
            default: UInt64(entries * 32)
            }
        }

        func stat(_ address: UInt64) -> ResultCode {
            let length = size
            let links: UInt64 = self == .binary ? 6 : self == .root ? 4 : entries > 0 ? 2 : 1
            return UserSpace.write(address, 224) { data in // sys/sys/stat.h
                data.update(repeating: 0)
                data.put(0, 1)       // st_dev
                data.put(8, rawValue)
                data.put(16, links)
                data.put(24, mode, width: 2)
                if self == .console { data.put(40, 1) }  // st_rdev
                data.put(112, length)
                data.put(120, (length + 511) / 512)
                data.put(128, 4096, width: 4)
            } ? .value(0) : .error(14)
        }
    }

    private struct File {
        let node: Node
        var flags: UInt32
        var offset = 0
    }

    private var files = InlineArray<19, File?>(repeating: nil)
    private var cwd: Node = .root

    init() {
        files[0] = File(node: .console, flags: 0)
        files[1] = File(node: .console, flags: 1)
        files[2] = File(node: .console, flags: 1)
    }

    private func node(_ fd: Int) -> Node? {
        guard fd >= 0 && fd < files.count else { return nil }
        return files[fd]?.node
    }

    mutating func onExec() {
        for i in 0..<files.count {
            if let file = files[i], file.flags & Self.closeOnExec != 0 { files[i] = nil }
        }
    }

    private enum Lookup {
        case found(Node)
        case error(UInt64)
    }

    private func lookup(_ address: UInt64, at fd: Int = -100, allowEmpty: Bool = false) -> Lookup {
        UserSpace.string(address) { path -> Lookup in
            guard path.count < 1024 else { return .error(63) } // PATH_MAX
            if path.isEmpty && !allowEmpty { return .error(2) }
            var current = cwd
            if !path.isEmpty && path[0] == 47 {
                current = .root
            } else if fd != -100 { // AT_FDCWD
                guard let dir = node(fd) else { return .error(9) }
                current = dir
            }
            var i = 0
            while i < path.count {
                guard current.entries > 0 else { return .error(20) }
                if path[i] == 47 { i += 1; continue }
                let start = i
                while i < path.count && path[i] != 47 { i += 1 }
                guard i - start <= 255 else { return .error(63) }
                let name = path.extracting(start..<i)
                var match: Node?
                for j in 0..<current.entries {
                    match = current.entry(j) { name.equals($0) ? $1 : nil }
                    if match != nil { break }
                }
                guard let match else { return .error(2) }
                current = match
            }
            return .found(current)
        } ?? .error(14)
    }

    static func executable(_ path: UInt64) -> Bool {
        Filesystem().canExecute(path)
    }

    func canExecute(_ path: UInt64) -> Bool {
        if case .found(.binary) = lookup(path) { return true }
        return false
    }

    private mutating func open(_ path: UInt64, at fd: Int, flags: UInt32) -> ResultCode {
        // Read-only, O_NONBLOCK, O_NOFOLLOW, O_CREAT, O_TRUNC, O_EXCL,
        // O_NOCTTY, O_DIRECTORY and O_CLOEXEC. No symlinks or device opens.
        guard flags & 3 != 3, flags & ~0x0012_8f07 == 0 else { return .error(22) }
        switch lookup(path, at: fd) {
        case .error(let e):
            return .error(e == 2 && flags & 0x200 != 0 ? 30 : e)
        case .found(let node):
            if flags & 0xa00 == 0xa00 { return .error(17) }
            if flags & 0x20000 != 0 && node.entries == 0 { return .error(20) }
            if flags & 0x403 != 0 { return .error(node.entries > 0 ? 21 : 30) }
            for i in 0..<files.count where files[i] == nil {
                files[i] = File(node: node, flags: flags)
                return .value(UInt64(i))
            }
            return .error(24)
        }
    }

    private static func read(_ file: File, into address: UInt64, count: UInt64) -> ResultCode {
        guard file.node.entries == 0 else { return .error(21) }
        guard count <= Int.max else { return .error(22) }
        func copy(_ source: Span<UInt8>) -> ResultCode {
            let n = min(Int(count), source.count - file.offset)
            if n == 0 { return .value(0) }
            return UserSpace.write(address, UInt64(n)) { output in
                for i in 0..<n { output[i] = source[file.offset + i] }
            } ? .value(UInt64(n)) : .error(14)
        }
        if file.node == .binary { return Platform.withRescue(copy) }
        return copy(motd.utf8Span.span)
    }

    private static func list(_ file: File, _ r: UserFrame) -> ResultCode {
        guard file.node.entries > 0 else { return .error(20) }
        guard r.x2 <= Int.max else { return .error(22) }
        let available = file.node.entries - file.offset
        let count = min(available, Int(r.x2) / 32)
        if available > 0 && count == 0 { return .error(22) }
        if count > 0 {
            let ok = UserSpace.write(r.x1, UInt64(count * 32)) { data in
                data.update(repeating: 0)
                for i in 0..<count {
                    let index = file.offset + i
                    file.node.entry(index) { name, node in
                        let text = name.utf8Span.span
                        let p = i * 32  // sys/sys/dirent.h
                        data.put(p, node.rawValue)
                        data.put(p + 8, UInt64(index + 1)) // next directory cookie
                        data.put(p + 16, 32, width: 2)
                        data[p + 18] = UInt8(node.mode >> 12)
                        data.put(p + 20, UInt64(text.count), width: 2)
                        for j in 0..<text.count { data[p + 24 + j] = text[j] }
                    }
                }
            }
            if !ok { return .error(14) }
        }
        if r.x3 != 0 && !UserSpace.write(r.x3, 8, { $0.put(0, UInt64(file.offset)) }) {
            return .error(14)
        }
        return .value(UInt64(count * 32))
    }

    mutating func call(_ r: UserFrame) -> ResultCode? {
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        switch r.x8 {
        case 5: return open(r.x0, at: -100, flags: UInt32(truncatingIfNeeded: r.x1))
        case 499: return open(r.x1, at: fd, flags: UInt32(truncatingIfNeeded: r.x2))
        case 551: return node(fd)?.stat(r.x1) ?? .error(9)
        case 12, 13, 33, 58, 376, 489, 500, 552: // chdir, access, readlink and *at
            let at = r.x8 == 489 || r.x8 == 500 || r.x8 == 552
            let flags = r.x8 == 489 || r.x8 == 552 ? UInt32(truncatingIfNeeded: r.x3) : 0
            let allowed: UInt32 = r.x8 == 489 ? 0x4300 : 0x4200
            guard flags & ~allowed == 0 else { return .error(22) }
            let result: Lookup
            if r.x8 == 13 {
                guard let entry = node(fd) else { return .error(9) }
                result = .found(entry)
            } else {
                result = lookup(at ? r.x1 : r.x0, at: at ? fd : -100, allowEmpty: flags & 0x4000 != 0)
            }
            switch result {
            case .error(let e): return .error(e)
            case .found(let entry):
                switch r.x8 {
                case 12, 13:
                    guard entry.entries > 0 else { return .error(20) }
                    cwd = entry
                    return .value(0)
                case 552: return entry.stat(r.x2)
                case 58, 500: return .error(22) // no symbolic links
                default:
                    let mode = UInt32(truncatingIfNeeded: at ? r.x2 : r.x1)
                    if mode > 7 { return .error(22) }
                    if mode & 2 != 0 { return .error(30) }
                    return mode & 1 != 0 && entry == .motd ? .error(13) : .value(0)
                }
            }
        case 326: // __getcwd
            func copy(_ path: String) -> ResultCode {
                let text = path.utf8Span.span
                let size = UInt64(text.count + 1)
                guard r.x1 >= size else { return .error(34) }
                return UserSpace.write(r.x0, size) { data in
                    for i in 0..<text.count { data[i] = text[i] }
                    data[text.count] = 0
                } ? .value(0) : .error(14)
            }
            switch cwd {
            case .etc: return copy("/etc")
            case .rescue: return copy("/rescue")
            default: return copy("/")
            }
        case 569: // copy_file_range requires two regular files.
            let output = Int(Int32(truncatingIfNeeded: r.x2))
            guard node(fd) != nil, node(output) == .console, output != 0 else { return .error(9) }
            return .error(22)
        case 3, 4, 6, 54, 92, 121, 554:
            guard fd >= 0, fd < files.count, let file = files[fd] else { return .error(9) }
            switch r.x8 {
            case 4, 121: // write, writev to a live console
                return file.node == .console && fd != 0 ? nil : .error(9)
            case 54: return file.node == .console ? nil : .error(25)
            case 6:
                files[fd] = nil
                return .value(0)
            case 92:
                switch r.x1 {
                case 1: return .value(file.flags & Self.closeOnExec != 0 ? 1 : 0) // F_GETFD
                case 2: // F_SETFD
                    guard r.x2 <= 1 else { return .error(22) }
                    if r.x2 == 1 { files[fd]?.flags |= Self.closeOnExec }
                    else { files[fd]?.flags &= ~Self.closeOnExec }
                    return .value(0)
                case 3: return .value(UInt64(file.flags & 7)) // F_GETFL
                case 21: return .value(0) // F_ISUNIONSTACK
                default: return nil
                }
            case 3 where file.node == .console:
                return fd == 0 ? nil : .error(9)
            default:
                let result = r.x8 == 3 ? Self.read(file, into: r.x1, count: r.x2) : Self.list(file, r)
                if case .value(let bytes) = result {
                    files[fd]?.offset += Int(bytes) / (r.x8 == 3 ? 1 : 32)
                }
                return result
            }
        default: return nil
        }
    }
}
