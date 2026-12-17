// FreeBSD 15.2 LP64 ABI. Encode fields explicitly, including zero padding,
// without copying Swift object representations across the user boundary.
private extension MutableSpan where Element == UInt8 {
    mutating func put(_ offset: Int, _ value: UInt64, width: Int = 8) {
        for i in 0..<width {
            self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i))
        }
    }
}

// FreeBSD termios and process group ioctls (sys/sys/_termios.h, ttycom.h).
// Synchronous UART output has no drain queue. Input is either canonical
// (short reads share a completed line) or byte-at-a-time for libedit.
private struct SerialLine {
    var session: UInt64?
    var foreground: UInt64?
    private var inputFlags: UInt64 = 0x100        // ICRNL
    private var outputFlags: UInt64 = 0
    private var localFlags: UInt64 = 0x10b        // ICANON | ECHO | ECHOE | ECHOKE
    private var controls: InlineArray<20, UInt8> = [
        4, 255, 255, 127, 23, 21, 18, 8, 3, 28, 26, 25, 17, 19, 22, 15, 1, 0, 20, 255
    ]
    private var pending = InlineArray<1024, UInt8>(repeating: 0)
    private var cursor = 0
    private var length = 0
    private var ready = false

    func output(_ byte: UInt8) {
        if byte == 10 && outputFlags & 3 == 3 { uart_write(13) } // OPOST | ONLCR
        uart_write(byte)
    }

    private mutating func flush() {
        ready = false
        cursor = 0
        length = 0
    }

    mutating func read(_ address: UInt64, _ count: UInt64, nonblocking: Bool) -> ResultCode {
        if count == 0 { return .value(0) }
        guard count <= Int.max else { return .error(22) }
        let canonical = localFlags & 0x100 != 0
        let echo = localFlags & 8 != 0
        while !ready {
            if nonblocking && uart_ready() == 0 { return .error(35) }
            var input = uart_read()
            if inputFlags & 0x20 != 0 { input &= 0x7f } // ISTRIP
            if input == 13 {
                if inputFlags & 0x80 != 0 { continue } // IGNCR
                if inputFlags & 0x100 != 0 { input = 10 }
            } else if input == 10 && inputFlags & 0x40 != 0 { input = 13 }
            let key = input
            func matches(_ index: Int) -> Bool { key != 255 && controls[index] == key }
            if localFlags & 0x80 != 0 && matches(8) { // VINTR
                flush()
                return .error(4)
            }
            if canonical && matches(0) { // VEOF
                ready = true
            } else if canonical && (matches(3) || matches(7) || matches(5)) { // erase or kill
                while length > 0 {
                    length -= 1
                    if echo {
                        output(8)
                        output(32)
                        output(8)
                    }
                    if !matches(5) { break }
                }
            } else {
                let end = !canonical || input == 10 || matches(1) || matches(2)
                if length == pending.count - 1 && !end { continue }
                pending[length] = input
                length += 1
                if echo { output(input) }
                ready = end
            }
        }
        let n = min(length - cursor, Int(count))
        if n > 0 {
            guard UserSpace.write(address, UInt64(n), { output in
                for i in 0..<n { output[i] = pending[cursor + i] }
            }) else { return .error(14) }
        }
        cursor += n
        if cursor == length { flush() }
        return .value(UInt64(n))
    }

    mutating func ioctl(_ command: UInt64, _ address: UInt64) -> ResultCode {
        func word(_ data: Span<UInt8>, _ offset: Int) -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<4 { value |= UInt64(data[offset + i]) << (8 * i) }
            return value
        }
        switch command {
        case 0x2000_7461: // TIOCSCTTY
            guard let session else { return .error(1) }
            if foreground == nil { foreground = session }
            return .value(0)
        case 0x4004_7463, 0x4004_7477: // TIOCGSID, TIOCGPGRP
            guard let session, let foreground else { return .error(25) }
            let id = command == 0x4004_7463 ? session : foreground
            return UserSpace.write(address, 4) { $0.put(0, id, width: 4) } ? .value(0) : .error(14)
        case 0x8004_7476: // TIOCSPGRP
            guard foreground != nil else { return .error(25) }
            guard let group = UserSpace.read(address, 4, { word($0, 0) }) else { return .error(14) }
            guard group > 0, group <= Int32.max else { return .error(22) }
            foreground = group
            return .value(0)
        case 0x402c_7413: // TIOCGETA
            return UserSpace.write(address, 44) { data in
                data.put(0, inputFlags, width: 4)
                data.put(4, outputFlags, width: 4)
                data.put(8, 0xb00, width: 4) // CS8 | CREAD
                data.put(12, localFlags, width: 4)
                for i in 0..<20 { data[16 + i] = controls[i] }
                data.put(36, 115200, width: 4)
                data.put(40, 115200, width: 4)
            } ? .value(0) : .error(14)
        case 0x802c_7414, 0x802c_7415, 0x802c_7416: // TIOCSETA, TIOCSETAW, TIOCSETAF
            return UserSpace.read(address, 44) { data -> ResultCode in
                guard word(data, 8) & ~UInt64(1) == 0xb00, word(data, 36) == 115200,
                      word(data, 40) == 115200 else { return .error(22) }
                let flags = word(data, 12)
                if flags & 0x100 == 0 && (data[32] != 1 || data[33] != 0) { return .error(22) }
                inputFlags = word(data, 0)
                outputFlags = word(data, 4)
                localFlags = flags
                for i in 0..<20 { controls[i] = data[16 + i] }
                if command == 0x802c_7416 { flush() }
                if flags & 0x100 == 0 && length > 0 { ready = true }
                return .value(0)
            } ?? .error(14)
        default: return .error(25) // ENOTTY
        }
    }
}

struct Filesystem {
    private static let motd = "Welcome to SwiftBSD.\n"
    private static let closeOnExec: UInt32 = 0x0010_0000

    private enum Directory: UInt64 {
        case root = 2, etc, rescue, bin, lib, libexec, sbin, usr, usrBin, usrLib, dev, usrShare, usrMisc

        var parent: Directory {
            switch self {
            case .usrBin, .usrLib, .usrShare: .usr
            case .usrMisc: .usrShare
            default: .root
            }
        }

        var links: UInt64 {
            switch self {
            case .root: 10 // dot, dotdot, eight child directories
            case .usr: 5
            case .usrShare: 3
            default: 2
            }
        }

        // Use the literals in place, so no heap-backed paths are constructed.
        func withPath<T>(_ body: (String) -> T) -> T {
            switch self {
            case .root: body("/")
            case .dev: body("/dev")
            case .etc: body("/etc")
            case .rescue: body("/rescue")
            case .bin: body("/bin")
            case .lib: body("/lib")
            case .libexec: body("/libexec")
            case .sbin: body("/sbin")
            case .usr: body("/usr")
            case .usrBin: body("/usr/bin")
            case .usrLib: body("/usr/lib")
            case .usrShare: body("/usr/share")
            case .usrMisc: body("/usr/share/misc")
            }
        }

        // One listing serves lookup, stat and getdirentries. A visitor can
        // stop at a match or at the boundary of the caller's output buffer.
        func visit(_ body: (Span<UInt8>, Node) -> Bool) {
            func entry(_ name: String, _ child: Node) -> Bool {
                body(name.utf8Span.span, child)
            }
            guard entry(".", .dir(self)), entry("..", .dir(parent)) else { return }
            switch self {
            case .root:
                guard entry("bin", .dir(.bin)), entry("dev", .dir(.dev)), entry("etc", .dir(.etc)),
                      entry("lib", .dir(.lib)), entry("libexec", .dir(.libexec)),
                      entry("rescue", .dir(.rescue)), entry("sbin", .dir(.sbin)) else { return }
                _ = entry("usr", .dir(.usr))
            case .usr:
                guard entry("bin", .dir(.usrBin)), entry("lib", .dir(.usrLib)) else { return }
                _ = entry("share", .dir(.usrShare))
            case .usrShare: _ = entry("misc", .dir(.usrMisc))
            case .dev:
                guard entry("console", .console), entry("null", .null) else { return }
                _ = entry("tty", .tty)
            case .rescue:
                // Hard links to the shared, immutable rescue executable.
                guard entry("cat", .binary), entry("echo", .binary), entry("ls", .binary),
                      entry("pwd", .binary), entry("sh", .binary) else { return }
                _ = entry("test", .binary)
            case .etc:
                guard entry("motd", .motd) else { return }
                fallthrough
            default:
                let executable = self == .bin || self == .sbin || self == .usrBin || self == .libexec
                for index in 0..<World.count {
                    let more = World.withEntry(index) { path, _ -> Bool in
                        var i = path.count
                        while i > 0 && path[i - 1] != 47 { i -= 1 }
                        guard i > 1, i < path.count,
                              withPath({ path.extracting(0..<(i - 1)).equals($0) }) else { return true }
                        return body(path.extracting(i..<path.count), .world(index, executable))
                    }
                    if more != true { return }
                }
            }
        }
    }

    private enum Node: Equatable {
        case dir(Directory), motd, binary, console, null, tty, world(Int, Bool)

        var inode: UInt64 {
            switch self {
            case .dir(let dir): dir.rawValue
            case .motd: 32
            case .binary: 33
            case .console: 34
            case .null: 35
            case .tty: 36
            case .world(let index, _): UInt64(64 + index)
            }
        }

        var directory: Directory? {
            if case .dir(let dir) = self { return dir }
            return nil
        }

        var device: Bool { self == .console || self == .null || self == .tty }

        var mode: UInt64 {
            switch self {
            case .binary, .world(_, true): 0o100555
            case .motd, .world(_, false): 0o100444
            case .console, .null, .tty: 0o020666
            case .dir: 0o040555
            }
        }

        func contents<T>(_ body: (Span<UInt8>) -> T) -> T? {
            switch self {
            case .binary: return Platform.withRescue(body)
            case .motd: return body(Filesystem.motd.utf8Span.span)
            case .world(let index, _): return World.withEntry(index) { _, data in body(data) }
            default: return nil
            }
        }

        var size: UInt64 {
            if case .dir(let dir) = self {
                var total: UInt64 = 0
                dir.visit { name, _ in
                    total += UInt64(Filesystem.recordSize(name.count))
                    return true
                }
                return total
            }
            return contents { UInt64($0.count) } ?? 0
        }

        func stat(_ address: UInt64) -> ResultCode {
            let length = size
            let links: UInt64 = self == .binary ? 6 : directory?.links ?? 1
            return UserSpace.write(address, 224) { data in // sys/sys/stat.h
                data.update(repeating: 0)
                data.put(0, 1)       // st_dev
                data.put(8, inode)
                data.put(16, links)
                data.put(24, mode, width: 2)
                if device { data.put(40, inode) }  // st_rdev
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

    // Descriptor flags are private to one fd. Duplicates refer to the
    // same open file description and therefore share position and F_SETFL.
    private struct Descriptor {
        let slot: Int
        var closeOnExec: Bool
    }
    private var descriptors = InlineArray<19, Descriptor?>(repeating: nil)
    private var files = InlineArray<19, File?>(repeating: nil)
    private var cwd: Directory = .root
    private var line = SerialLine()

    init() {
        for fd in 0...2 {
            descriptors[fd] = Descriptor(slot: fd, closeOnExec: false)
            files[fd] = File(node: .console, flags: fd == 0 ? 0 : 1)
        }
    }

    func writeConsole(_ byte: UInt8) { line.output(byte) }

    mutating func newSession(_ id: UInt64) {
        line.session = id
        line.foreground = nil
    }

    private func node(_ fd: Int) -> Node? {
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd] else { return nil }
        return files[handle.slot]?.node
    }

    private mutating func close(_ fd: Int) {
        guard let handle = descriptors[fd] else { return }
        descriptors[fd] = nil
        for i in 0..<descriptors.count where descriptors[i]?.slot == handle.slot { return }
        files[handle.slot] = nil
    }

    mutating func onExec() {
        for i in 0..<descriptors.count where descriptors[i]?.closeOnExec == true { close(i) }
    }

    private mutating func duplicate(_ source: Int, _ target: Int, fixed: Bool, cloexec: Bool) -> ResultCode {
        guard let handle = descriptors[source] else { return .error(9) }
        guard target >= 0 && target < descriptors.count else { return .error(fixed ? 9 : 22) }
        if fixed && target == source { return .value(UInt64(source)) }
        for i in target..<descriptors.count where fixed || descriptors[i] == nil {
            if fixed { close(i) }
            descriptors[i] = Descriptor(slot: handle.slot, closeOnExec: cloexec)
            return .value(UInt64(i))
        }
        return .error(24)
    }

    private enum Lookup {
        case found(Node)
        case error(UInt64)
    }

    private func lookup(_ address: UInt64, at fd: Int = -100, allowEmpty: Bool = false) -> Lookup {
        UserSpace.string(address) { path -> Lookup in
            guard path.count < 1024 else { return .error(63) } // PATH_MAX
            if path.isEmpty && !allowEmpty { return .error(2) }
            var current = Node.dir(cwd)
            if !path.isEmpty && path[0] == 47 {
                current = .dir(.root)
            } else if fd != -100 { // AT_FDCWD
                guard let dir = node(fd) else { return .error(9) }
                current = dir
            }
            var i = 0
            while i < path.count {
                guard let dir = current.directory else { return .error(20) }
                if path[i] == 47 { i += 1; continue }
                let start = i
                while i < path.count && path[i] != 47 { i += 1 }
                guard i - start <= 255 else { return .error(63) }
                let name = path.extracting(start..<i)
                var match: Node?
                dir.visit { candidate, child in
                    guard name.count == candidate.count else { return true }
                    for j in 0..<name.count where candidate[j] != name[j] { return true }
                    match = child
                    return false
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
        withExecutable(path) { _ in true } ?? false
    }

    func withContents<T>(_ fd: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        node(Int(Int32(truncatingIfNeeded: fd)))?.contents(body)
    }

    func withExecutable<T>(_ path: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard case .found(let entry) = lookup(path), entry.mode & 1 != 0 else { return nil }
        return entry.contents(body)
    }

    private mutating func open(_ path: UInt64, at fd: Int, flags: UInt32) -> ResultCode {
        // Read-only, O_NONBLOCK, O_NOFOLLOW, O_CREAT, O_TRUNC, O_EXCL,
        // O_APPEND, O_NOCTTY, O_DIRECTORY, O_CLOEXEC and O_VERIFY.
        guard flags & 3 != 3, flags & ~0x0032_8f0f == 0 else { return .error(22) }
        switch lookup(path, at: fd) {
        case .error(let e):
            return .error(e == 2 && flags & 0x200 != 0 ? 30 : e)
        case .found(let node):
            if flags & 0xa00 == 0xa00 { return .error(17) }
            if flags & 0x20000 != 0 && node.directory == nil { return .error(20) }
            if !node.device && flags & 0x403 != 0 { return .error(node.directory != nil ? 21 : 30) }
            if node == .tty && line.foreground == nil { return .error(6) }
            for fd in 0..<descriptors.count where descriptors[fd] == nil {
                for i in 0..<files.count where files[i] == nil {
                    files[i] = File(node: node == .tty ? .console : node, flags: flags & 15)
                    descriptors[fd] = Descriptor(slot: i, closeOnExec: flags & Self.closeOnExec != 0)
                    return .value(UInt64(fd))
                }
            }
            return .error(24)
        }
    }

    private static func read(_ file: File, into address: UInt64, count: UInt64) -> ResultCode {
        guard file.node.directory == nil else { return .error(21) }
        guard count <= Int.max else { return .error(22) }
        func copy(_ source: Span<UInt8>) -> ResultCode {
            let n = min(Int(count), source.count - file.offset)
            if n == 0 { return .value(0) }
            return UserSpace.write(address, UInt64(n)) { output in
                for i in 0..<n { output[i] = source[file.offset + i] }
            } ? .value(UInt64(n)) : .error(14)
        }
        return file.node.contents(copy) ?? .error(9)
    }

    // _GENERIC_DIRLEN from sys/sys/dirent.h. Include the trailing NUL, then
    // round the complete record up to an eight-byte boundary.
    private static func recordSize(_ nameLength: Int) -> Int { (24 + nameLength + 8) & ~7 }

    private static func list(_ file: File, _ r: UserFrame) -> ResultCode {
        guard let dir = file.node.directory else { return .error(20) }
        guard r.x2 <= Int.max else { return .error(22) }
        // Measure whole records before copying. A valid short read need not
        // have writable pages for the entire byte count requested by the user.
        func batch(_ emit: (Int, Int, Span<UInt8>, Node) -> Void) -> Int {
            var offset = 0
            var count = 0
            dir.visit { name, child in
                let length = recordSize(name.count)
                offset += length
                if offset <= file.offset { return true }
                if count + length > Int(r.x2) { return false }
                emit(count, length, name, child)
                count += length
                return true
            }
            return count
        }
        let count = batch { _, _, _, _ in }
        if count == 0 && file.offset < file.node.size { return .error(22) }
        if count > 0 {
            let ok = UserSpace.write(r.x1, UInt64(count)) { data in
                data.update(repeating: 0)
                _ = batch { p, length, name, node in
                    data.put(p, node.inode)
                    data.put(p + 8, UInt64(file.offset + p + length))
                    data.put(p + 16, UInt64(length), width: 2)
                    data[p + 18] = UInt8(node.mode >> 12)
                    data.put(p + 20, UInt64(name.count), width: 2)
                    for i in 0..<name.count { data[p + 24 + i] = name[i] }
                }
            }
            if !ok { return .error(14) }
        }
        if r.x3 != 0 && !UserSpace.write(r.x3, 8, { $0.put(0, UInt64(file.offset)) }) {
            return .error(14)
        }
        return .value(UInt64(count))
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
                    guard let dir = entry.directory else { return .error(20) }
                    cwd = dir
                    return .value(0)
                case 552: return entry.stat(r.x2)
                case 58, 500: return .error(22) // no symbolic links
                default:
                    let mode = UInt32(truncatingIfNeeded: at ? r.x2 : r.x1)
                    if mode > 7 { return .error(22) }
                    if mode & 2 != 0 && !entry.device { return .error(30) }
                    return mode & 1 != 0 && entry.mode & 1 == 0 ? .error(13) : .value(0)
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
            return cwd.withPath(copy)
        case 569: // copy_file_range requires two regular files.
            let output = Int(Int32(truncatingIfNeeded: r.x2))
            guard node(fd) != nil, node(output)?.device == true else { return .error(9) }
            return .error(22)
        case 575: // close_range
            let first = Int(UInt32(truncatingIfNeeded: r.x0))
            let last = Int(UInt32(truncatingIfNeeded: r.x1))
            guard first <= last, r.x2 == 0 || r.x2 == 4 else { return .error(22) }
            for i in 0..<descriptors.count where i >= first && i <= last {
                if r.x2 == 4 { descriptors[i]?.closeOnExec = true } else { close(i) }
            }
            return .value(0)
        case 3, 4, 6, 41, 54, 90, 92, 121, 554:
            guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
                  let file = files[handle.slot] else { return .error(9) }
            switch r.x8 {
            case 4, 121: // write, writev
                guard file.flags & 3 != 0 else { return .error(9) }
                if file.node == .null { return Self.discard(r) }
                return nil // UART output is handled by the platform
            case 54:
                guard file.node == .console else { return .error(25) }
                return line.ioctl(r.x1, r.x2)
            case 6:
                close(fd)
                return .value(0)
            case 41: return duplicate(fd, 0, fixed: false, cloexec: false)
            case 90: return duplicate(fd, Int(Int32(truncatingIfNeeded: r.x1)), fixed: true, cloexec: false)
            case 92:
                let arg = Int(Int32(truncatingIfNeeded: r.x2))
                switch r.x1 {
                case 0, 10, 17, 18:
                    return duplicate(fd, arg, fixed: r.x1 == 10 || r.x1 == 18, cloexec: r.x1 >= 17)
                case 1: return .value(handle.closeOnExec ? 1 : 0) // F_GETFD
                case 2: // F_SETFD
                    guard arg == 0 || arg == 1 else { return .error(22) }
                    descriptors[fd]?.closeOnExec = arg == 1
                    return .value(0)
                case 3: return .value(UInt64(file.flags)) // F_GETFL
                case 4: // F_SETFL: O_NONBLOCK, O_APPEND
                    guard arg >= 0 && arg <= 15 else { return .error(22) }
                    files[handle.slot]?.flags = (file.flags & 3) | (UInt32(arg) & 12)
                    return .value(0)
                case 21: return .value(0) // F_ISUNIONSTACK
                default: return nil
                }
            default:
                guard file.flags & 3 != 1 else { return .error(9) }
                if r.x8 == 3 {
                    if file.node == .null { return .value(0) }
                    if file.node == .console {
                        return line.read(r.x1, r.x2, nonblocking: file.flags & 4 != 0)
                    }
                }
                let result = r.x8 == 3 ? Self.read(file, into: r.x1, count: r.x2) : Self.list(file, r)
                if case .value(let bytes) = result { files[handle.slot]?.offset += Int(bytes) }
                return result
            }
        default: return nil
        }
    }

    private static func discard(_ r: UserFrame) -> ResultCode {
        if r.x8 == 4 { return r.x2 <= Int.max ? .value(r.x2) : .error(22) }
        guard r.x2 <= 1024 else { return .error(22) }
        if r.x2 == 0 { return .value(0) }
        return UserSpace.read(r.x1, r.x2 * 16) { vectors -> ResultCode in
            var total: UInt64 = 0
            for i in 0..<Int(r.x2) {
                var length: UInt64 = 0
                for j in 0..<8 { length |= UInt64(vectors[i * 16 + 8 + j]) << (8 * j) }
                guard length <= UInt64(Int.max) - total else { return .error(22) }
                total += length
            }
            return .value(total)
        } ?? .error(14)
    }
}
