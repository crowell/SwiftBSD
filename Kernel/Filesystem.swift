// FreeBSD 15.2 LP64 ABI. Encode fields explicitly, including zero padding,
// without copying Swift object representations across the user boundary.
extension MutableSpan where Element == UInt8 {
    mutating func put(_ offset: Int, _ value: UInt64, width: Int = 8) {
        for i in 0..<width {
            self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i))
        }
    }
}

#if hasFeature(Embedded) && ((arch(x86_64) && !GRAPHICS) || (NATIVE_DISK && FRAMEBUFFER && !XFCE))
typealias TerminalDevice = VideoConsole
#elseif GRAPHICS
typealias TerminalDevice = Display
#else
enum TerminalDevice {
    static func read() -> UInt8 { uart_read() }
    static func ready() -> UInt8 { uart_ready() }
    static func write(_ byte: UInt8) { uart_write(byte) }
}
#endif

// FreeBSD termios and process group ioctls (sys/sys/_termios.h, ttycom.h).
// Synchronous UART output has no drain queue. Input is either canonical
// (short reads share a completed line) or byte-at-a-time for libedit.
private struct SerialLine {
    var session: UInt64?
    var foreground: UInt64?
    private var inputFlags: UInt64 = 0x100        // ICRNL
    private var outputFlags: UInt64 = 0
    private var controlFlags: UInt64 = 0xb00      // CS8 | CREAD
    private var localFlags: UInt64 = 0x10b        // ICANON | ECHO | ECHOE | ECHOKE
    private var controls: InlineArray<20, UInt8> = [
        4, 255, 255, 127, 23, 21, 18, 8, 3, 28, 26, 25, 17, 19, 22, 15, 1, 0, 20, 255
    ]
    private var pending = InlineArray<1024, UInt8>(repeating: 0)
    private var cursor = 0
    private var length = 0
    private var ready = false

    func output(_ byte: UInt8) {
        if byte == 10 && outputFlags & 3 == 3 { TerminalDevice.write(13) } // OPOST | ONLCR
        TerminalDevice.write(byte)
    }

    private mutating func flush() {
        ready = false
        cursor = 0
        length = 0
    }

    // Both read and poll run the line discipline. Poll may consume UART
    // bytes into pending, but never consumes the resulting line or EOF.
    mutating func prepare(nonblocking: Bool) -> UInt64? {
        let canonical = localFlags & 0x100 != 0
        let echo = localFlags & 8 != 0
        while !ready {
            if nonblocking && TerminalDevice.ready() == 0 { return 35 }
            var input = TerminalDevice.read()
            if inputFlags & 0x20 != 0 { input &= 0x7f } // ISTRIP
            if input == 13 {
                if inputFlags & 0x80 != 0 { continue } // IGNCR
                if inputFlags & 0x100 != 0 { input = 10 }
            } else if input == 10 && inputFlags & 0x40 != 0 { input = 13 }
            let key = input
            func matches(_ index: Int) -> Bool { key != 255 && controls[index] == key }
            if localFlags & 0x80 != 0 && matches(8) { // VINTR
                flush()
                return 4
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
        return nil
    }

    mutating func read(_ address: UInt64, _ count: UInt64, nonblocking: Bool,
                       continuing: Bool = false) -> ResultCode {
        // Do not start a second line just because a readv has free vectors.
        if continuing && !ready { return .value(0) }
        if count == 0 { return .value(0) }
        guard count <= Int.max else { return .error(22) }
        if let error = prepare(nonblocking: nonblocking) { return .error(error) }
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
        case 0x8010_6678: // FIODGNAME, used by ttyname_r(3)
            guard let (length, destination) = UserSpace.read(address, 16, {
                (word($0, 0), word($0, 8) | word($0, 12) << 32)
            }) else { return .error(14) }
            let name = "ttyu0".utf8Span.span
            guard length > name.count && length <= Int32.max else { return .error(22) }
            return UserSpace.write(destination, UInt64(name.count + 1)) { bytes in
                for i in 0..<name.count { bytes[i] = name[i] }
                bytes[name.count] = 0
            } ? .value(0) : .error(14)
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
                data.put(8, controlFlags, width: 4)
                data.put(12, localFlags, width: 4)
                for i in 0..<20 { data[16 + i] = controls[i] }
                data.put(36, 115200, width: 4)
                data.put(40, 115200, width: 4)
            } ? .value(0) : .error(14)
        case 0x802c_7414, 0x802c_7415, 0x802c_7416: // TIOCSETA, TIOCSETAW, TIOCSETAF
            return UserSpace.read(address, 44) { data -> ResultCode in
                let control = word(data, 8)
                // A three-wire UART has no carrier detect. 3wire getty uses
                // CLOCAL, inheriting the console baud rate with sp#0.
                let rx = word(data, 36), tx = word(data, 40)
                if control & 1 == 0 {
                    guard control & ~UInt64(0xc000) == 0xb00,
                          (rx == 0 || rx == 115200), (tx == 0 || tx == 115200)
                    else { return .error(22) }
                }
                let flags = word(data, 12)
                if flags & 0x100 == 0 && (data[32] != 1 || data[33] != 0) { return .error(22) }
                if control & 1 == 0 { controlFlags = control }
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

#if (PACKAGES && XFCE) || (NATIVE_DISK && !XFCE)
// pw(8) and pwd_mkdb(8) write regular sibling files and atomically
// rename them. Only these names, ownership and modes may shadow /etc.
enum AccountFile {
    case group, master, passwd, pwd, spwd

    init?(_ name: Span<UInt8>, temporary: Bool) {
        if !temporary {
            if name.equals("group") { self = .group }
            else if name.equals("master.passwd") { self = .master }
            else if name.equals("passwd") { self = .passwd }
            else if name.equals("pwd.db") { self = .pwd }
            else if name.equals("spwd.db") { self = .spwd }
            else { return nil }
            return
        }
        if name.equals("pwd.db.tmp") { self = .pwd; return }
        if name.equals("spwd.db.tmp") { self = .spwd; return }
        let start: Int
        if name.count == 12 && name.extracting(0..<6).equals("group.") {
            self = .group
            start = 6
        } else if (name.count == 9 || name.count == 14) && name.extracting(0..<3).equals("pw.") {
            if name.count == 14 {
                guard name.extracting(9..<14).equals(".orig") else { return nil }
                self = .passwd
            } else { self = .master }
            start = 3
        } else { return nil }
        for i in start..<(start + 6) {
            switch name[i] {
            case 48...57, 65...90, 97...122: break
            default: return nil
            }
        }
    }

    var mode: UInt64 { self == .master || self == .spwd ? 0o600 : 0o644 }

    func accepts(_ file: FilePermissions) -> Bool {
        file.uid == 0 && file.gid == 0 && file.mode & ~mode == 0
    }
}
#endif

// The effective owner class takes precedence over group and other bits.
// Descriptors retain the access granted at open, including across login.
struct FilePermissions {
    var uid: UInt64 = 0
    var gid: UInt64 = 0
    var mode: UInt64 = 0o600

    func access(_ requested: UInt64, user: UInt64, groups: borrowing GroupSet, directory: Bool) -> UInt64? {
        if user == 0 {
            return requested & 1 != 0 && !directory && mode & 0o111 == 0 ? 13 : nil
        }
        let shift = user == uid ? 6 : groups.contains(gid) ? 3 : 0
        let granted = (mode >> shift) & 7
        return requested & ~granted == 0 ? nil : 13
    }

    mutating func chown(_ owner: UInt64, _ group: UInt64, user: UInt64, groups: borrowing GroupSet) -> ResultCode {
        // uid_t and gid_t are 32-bit. All ones means leave unchanged.
        let u = owner & 0xffff_ffff
        let g = group & 0xffff_ffff
        let nextOwner = u == 0xffff_ffff ? uid : u
        let nextGroup = g == 0xffff_ffff ? gid : g
        if user != 0 {
            guard user == uid && nextOwner == uid else { return .error(1) }
            if nextGroup != gid, !groups.contains(nextGroup) { return .error(1) }
        }
        uid = nextOwner
        gid = nextGroup
        return .value(0)
    }
}

// LP64 time_t is signed. Preserve its bit pattern across stat and use
// signed order when an explicit mtime predates the original birth time.
struct FileTime {
    var seconds: UInt64 = 0
    var nanos: UInt64 = 0

    static var now: Self? {
        guard let wall = SystemInfo.realtime else { return nil }
        return Self(seconds: wall.seconds, nanos: wall.nanos)
    }

    func before(_ other: Self) -> Bool {
        seconds == other.seconds ? nanos < other.nanos :
            Int64(bitPattern: seconds) < Int64(bitPattern: other.seconds)
    }

    func store(_ output: inout MutableSpan<UInt8>, at offset: Int) {
        output.put(offset, seconds)
        output.put(offset + 8, nanos)
    }
}

extension Pipes.Timeouts {
    static func handles(_ r: UserFrame) -> Bool {
        let name = r.x2 & 0xffff_ffff
        return (r.x8 == 105 || r.x8 == 118) && r.x1 & 0xffff_ffff == 0xffff &&
            (name == 0x1005 || name == 0x1006)
    }

    mutating func option(_ r: UserFrame) -> ResultCode {
        let sending = r.x2 & 0xffff_ffff == 0x1005
        func load(_ bytes: Span<UInt8>, _ offset: Int, _ width: Int) -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<width { value |= UInt64(bytes[offset + i]) << (8 * i) }
            return value
        }
        if r.x8 == 105 {
            guard r.x4 & 0xffff_ffff >= 16 else { return .error(22) }
            guard let (sec, usec) = UserSpace.read(r.x3, 16, {
                (load($0, 0, 8), load($0, 8, 8))
            }) else { return .error(14) }
            guard sec <= Int64.max, usec < 1_000_000 else { return .error(33) } // EDOM
            // FreeBSD saturates seconds above INT32_MAX at SBT_MAX.
            let us = sec > Int32.max ? (UInt64(Int32.max) + 1) * 1_000_000 - 1 : sec * 1_000_000 + usec
            if sending { send = us }
            else { receive = us }
            return .value(0)
        }
        let us = sending ? send : receive
        guard let capacity = UserSpace.read(r.x4, 4, { load($0, 0, 4) }) else { return .error(14) }
        let n = min(capacity, 16)
        if n > 0 && !UserSpace.write(r.x3, n, { output in
            output.put(0, us / 1_000_000, width: min(8, output.count))
            if output.count > 8 { output.put(8, us % 1_000_000, width: output.count - 8) }
        }) { return .error(14) }
        return UserSpace.write(r.x4, 4) { $0.put(0, n, width: 4) } ? .value(0) : .error(14)
    }
}

struct FileTimes {
    var access = FileTime(), modified = FileTime(), changed = FileTime(), birth = FileTime()

    mutating func touch(_ now: FileTime) {
        modified = now
        changed = now
    }
}

// A mounted /data uses a fixed range separate from volatile roots.
// Unlinked files keep their slot until the last open description closes.
struct TemporaryFile {
    static func inode(_ index: Int) -> UInt64 {
        #if PACKAGES && XFCE
        // Overlay directories under /usr/local share st_dev with /data.
        // Their image inode numbers occupy the UInt32 range from 1024.
        // Keep legacy slot IDs stable and put larger slots above it.
        #if NATIVE_DISK
        if NativeDesktop.active && DataVolume.slots.contains(index) { return (1 << 60) + UInt64(index) }
        #endif
        if index >= 512 && DataVolume.slots.contains(index) { return (1 << 32) + UInt64(index) }
        #endif
        return UInt64(512 + index)
    }

    struct Name {
        var bytes = InlineArray<255, UInt8>(repeating: 0)
        var count = 0

        init() {}
        init(_ name: Span<UInt8>) {
            count = name.count  // lookup has already checked NAME_MAX
            for i in 0..<count { bytes[i] = name[i] }
        }
    }

    #if MAC_BIBA
    var biba = Biba.Level.high
    #endif
    var parent = -1
    var device: UInt64 = 3
    var mountedRoot = false
    var descriptorRoot = false
    // One-based index into Table.mounts for roots covering a base directory.
    // The parent of such a mount is not a volatile inode.
    var baseMount: UInt8 = 0
    #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
    var fatEntry: USBFAT.Entry?
    #endif
    var readOnly = false
    #if PACKAGES && XFCE
    // Small temporary files keep their own inline slot. Large files
    // borrow cache blocks without entering the persistent directory.
    var largeTemporary = false
    #endif
    // A secondary directory entry pins the original slot, even after
    // its initial name is removed. Link chains are never created.
    var linked: Int?
    var aliases = 0
    var links: Int { aliases + (name.count == 0 ? 0 : 1) }
    #if PACKAGES && XFCE
    var extent = 0
    // Two Int32s fit in the previous single link counter. Even a million
    // maximum-length names occupy less than 280 MiB of dirent records.
    struct Children {
        var directories: Int32 = 0
        var bytes: Int32 = 0
    }
    var children = Children()
    var run: Range<Int> { extent < 0 ? 0..<0 : extent..<(extent + PackagePool.count(size)) }
    #endif
    #if PACKAGES
    // Unlinked quotas can outlive the last description through mmap.
    var quotaNext: Int32 = -1

    func pinned(_ index: Int, writersOnly: Bool = false) -> Bool {
        #if XFCE
        if largeTemporary || DataVolume.slots.contains(index) || index >= DataVolume.inlineEnd {
            for block in run where UserSpace.fileBusy(DataVolume.fileCount + block, writersOnly: writersOnly) {
                return true
            }
            return false
        }
        #endif
        return UserSpace.fileBusy(index, writersOnly: writersOnly)
    }
    #endif
    func backing(_ index: Int) -> Int {
        #if PACKAGES && XFCE
        if largeTemporary || DataVolume.slots.contains(index) || index >= DataVolume.inlineEnd {
            return DataVolume.fileCount + max(0, extent)
        }
        #endif
        return index
    }
    func reusable(_ index: Int) -> Bool {
        guard opens == 0 && links == 0 else { return false }
        #if PACKAGES
        return !pinned(index)
        #else
        return true
        #endif
    }
    var handleGeneration: UInt64 = 0
    #if NETWORK && LOCAL_SOCKETS
    var socket = false
    #endif
    var isDirectory = false
    var isSymlink = false
    // A whiteout consumes a name slot, with no addressable file behind it.
    var isWhiteout = false
    // Passive user flags only. Never report immutable, append-only or
    // no-unlink without enforcing them on every mutation path.
    static let userFlagMask: UInt64 = 0x8a81 // NODUMP, SYSTEM, OFFLINE, ARCHIVE, HIDDEN
    var userFlags: UInt16 = 0
    // Volatile mknod entries are metadata, never handles into devfs.
    // Use the FIFO payload space so persistent inodes do not grow.
    enum Special {
        case none
        case fifo(Int?, owner: UInt32)
        case device(UInt64, type: UInt16)
    }
    var special = Special.none
    var name = Name()
    var opens = 0
    var attributes = FilePermissions()
    var times = FileTimes()
    var size = 0
}

struct Filesystem {
    private static let motd = "Welcome to SwiftBSD.\n"
    #if NATIVE_DISK
    private static let syncFlags: UInt32 = 0x0100_0080 // O_DSYNC and O_SYNC
    #else
    private static let syncFlags: UInt32 = 0
    #endif
    private static let pathFlag: UInt32 = 0x0040_0000 // O_PATH
    private static let emptyPath: UInt32 = 0x0200_0000 // O_EMPTY_PATH
    private static let closeOnFork: UInt32 = 0x0800_0000
    private static let closeOnExec: UInt32 = 0x0010_0000

    private enum Directory: Equatable {
        case root, etc, rescue, bin, lib, libexec, sbin, usr, usrBin, usrLib, dev, pts, dri, usrShare, usrMisc, tmp, run, varTmp, log, msgs, data
        case scratch(Int), base(Int)

        var inode: UInt64 {
            switch self {
            case .root: 2
            case .etc: 3
            case .rescue: 4
            case .bin: 5
            case .lib: 6
            case .libexec: 7
            case .sbin: 8
            case .usr: 9
            case .usrBin: 10
            case .usrLib: 11
            case .dev: 12
            case .pts: 21
            case .dri: 22
            case .usrShare: 13
            case .usrMisc: 14
            case .tmp: 15
            case .run: 16
            case .varTmp: 17
            case .log: 18
            case .msgs: 19
            case .data: 20
            case .scratch(let index): TemporaryFile.inode(index)
            case .base(let index): BaseImage.stat(index)?.inode ?? 0
            }
        }

        // Distinct negative indices reserve the writable roots. All
        // other directory slots remain stable across renames.
        var temporaryParent: Int? {
            switch self {
            case .tmp: -1
            case .run: -2
            case .varTmp: -3
            case .log: -5
            case .msgs: -6
            case .data: -4
            case .scratch(let index): index
            default: nil
            }
        }

        // Keep the image immutable. Package installations can atomically
        // shadow an existing leaf by renaming a file into this directory.
        var writableParent: Int? {
            #if PACKAGES && XFCE
            if case .base(let index) = self, Filesystem.dataMounted {
                return DataVolume.localParent(index)
            }
            #endif
            return temporaryParent
        }

        #if PACKAGES && XFCE
        // Lookups and readdir see the same merged directory. Unlike
        // /usr/local, /etc is never a general-purpose writable parent.
        var mergedParent: Int? {
            if case .base(let index) = self, Filesystem.dataMounted {
                return DataVolume.localParent(index, merging: true)
            }
            return nil
        }
        #endif

        static func temporary(_ index: Int) -> Directory {
            #if PACKAGES
            if index <= -7 { return .base(-7 - index) }
            #endif
            if index == -4 { return .data }
            if index == -6 { return .msgs }
            if index == -5 { return .log }
            if index == -3 { return .varTmp }
            if index == -2 { return .run }
            return index < 0 ? .tmp : .scratch(index)
        }

        var parent: Directory {
            switch self {
            case .usrBin, .usrLib, .usrShare: .usr
            case .usrMisc: .usrShare
            case .pts, .dri: .dev
            case .run, .log, .msgs, .varTmp:
                if let index = BaseImage.lookup(BaseImage.root, "var".utf8Span.span) {
                    .base(index)
                } else { .root }
            case .scratch(let i):
                Table.access { table in
                    let slot = Int(table.volume[i].baseMount)
                    if slot != 0, let covered = table.mounts.span[slot - 1]?.covered {
                        return covered.parent
                    }
                    return .temporary(table.volume[i].parent)
                }
            case .base(let index):
                if let ancestor = BaseImage.stat(index)?.parent, ancestor != BaseImage.root {
                    .base(ancestor)
                } else { .root }
            default: .root
            }
        }

        var links: UInt64 {
            switch self {
            case .root: return Filesystem.dataMounted ? 12 : 11
            case .usr: return 5
            case .usrShare: return 3
            case .tmp, .run, .log, .msgs, .varTmp, .data, .scratch:
                guard let parent = temporaryParent else { return 2 }
                return Table.access { table in
                    let persistent = Table.onDisk(parent)
                    #if PACKAGES && XFCE
                    if persistent {
                        return UInt64(2 + table.childCounts(parent).directories)
                    }
                    #endif
                    var n: UInt64 = 2
                    var entries = table.inodes(disk: persistent)
                    while let i = entries.next() {
                        if table.volume[i].parent == parent && table.volume[i].isDirectory &&
                            !table.volume[i].mountedRoot && table.volume[i].name.count > 0 { n += 1 }
                    }
                    return n
                }
            default: return 2
            }
        }

        // Use the literals in place, so no heap-backed paths are constructed.
        func withStaticPath<T>(_ body: (String) -> T) -> T? {
            switch self {
            case .root: body("/")
            case .dev: body("/dev")
            case .pts: body("/dev/pts")
            case .dri: body("/dev/dri")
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
            case .tmp: body("/tmp")
            case .run: body("/var/run")
            case .log: body("/var/log")
            case .msgs: body("/var/msgs")
            case .data: body("/data")
            case .varTmp: body("/var/tmp")
            case .scratch, .base: nil
            }
        }

        var baseIndex: Int? {
            switch self {
            case .root: BaseImage.active ? BaseImage.root : nil
            case .base(let i): i
            default: nil
            }
        }

        func fixedPath<T>(_ body: (Span<UInt8>) -> T) -> T? {
            if let index = baseIndex { return BaseImage.path(index, body) }
            return withStaticPath { body($0.utf8Span.span) }
        }

        func pin(_ delta: Int) {
            #if NATIVE_DISK
            if case .base(let i) = self { NativeFiles.pin(i, delta) }
            #endif
            if case .scratch(let i) = self {
                Table.access { table in
                    if delta < 0 { table.unpin(i) }
                    else { table.volume[i].opens += delta }
                }
            }
        }

        // Replace only the mount points. Every other name, including
        // /rescue, comes directly from the active base image.
        private func imageChild(_ name: Span<UInt8>, index: Int) -> Node? {
            if self == .root {
                if name.equals("tmp") { return .dir(.tmp) }
                if name.equals("dev") { return .dir(.dev) }
            }
            #if NATIVE_DISK && !XFCE
            if let parent = baseIndex, let account = NativeFiles.accountOverride(parent, name) {
                return .base(account)
            }
            #endif
            #if PACKAGES
            if name.equals("shells"), let copy = Table.access({ $0.shellList }), copy.image == index {
                return .temporary(copy.slot)
            }
            #endif
            if name.equals("log"), BaseImage.path(index, { $0.equals("/var/log") }) == true {
                Table.seed(index, at: .log)
                return .dir(.log)
            }
            if name.equals("msgs"), BaseImage.path(index, { $0.equals("/var/msgs") }) == true {
                return .dir(.msgs)
            }
            if name.equals("run"), BaseImage.path(index, { $0.equals("/var/run") }) == true {
                Table.seed(index, at: .run)
                return .dir(.run)
            }
            if name.equals("tmp"), BaseImage.path(index, { $0.equals("/var/tmp") }) == true {
                Table.seed(index, at: .varTmp)
                return .dir(.varTmp)
            }
            guard let info = BaseImage.stat(index) else { return nil }
            return info.mode & 0o170000 == 0o040000 ? .dir(.base(index)) : .base(index)
        }

        func child(_ name: Span<UInt8>) -> Node? {
            if name.equals(".") { return .dir(self) }
            if name.equals("..") { return .dir(parent) }
            if self == .root && name.equals("data") && Filesystem.dataMounted { return .dir(.data) }
            if let index = baseIndex {
                #if PACKAGES && XFCE
                if let parent = mergedParent, let item = Table.access({ $0.diskChild(parent, name) }) {
                    return item
                }
                #endif
                if let i = BaseImage.lookup(index, name) { return imageChild(name, index: i) }
                #if NATIVE_DISK
                #if XFCE && PACKAGES
                if NativeDesktop.active && writableParent != nil { return nil }
                #endif
                if let i = NativeFiles.lookup(index, name) { return imageChild(name, index: i) }
                #endif
                return nil
            }
            #if PACKAGES && XFCE
            if let parent = temporaryParent, Table.onDisk(parent) {
                return Table.access { $0.diskChild(parent, name) }
            }
            #endif
            #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
            let fold: Bool
            if case .scratch(let i) = self { fold = Table.access { $0.fatIndex(i) != nil } }
            else { fold = false }
            #endif
            var match: Node?
            visit { candidate, child in
                guard name.count == candidate.count else { return true }
                for j in 0..<name.count where candidate[j] != name[j] {
                    #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                    if fold && USBFAT.upper(candidate[j]) == USBFAT.upper(name[j]) { continue }
                    #endif
                    return true
                }
                match = child
                return false
            }
            return match
        }

        // One listing serves stat and getdirentries. A visitor can
        // stop at a match or at the boundary of the caller's output buffer.
        func visit(_ body: (Span<UInt8>, Node) -> Bool) {
            func entry(_ name: String, _ child: Node) -> Bool {
                body(name.utf8Span.span, child)
            }
            guard entry(".", .dir(self)), entry("..", .dir(parent)) else { return }
            if self == .root && Filesystem.dataMounted && !entry("data", .dir(.data)) { return }
            if let index = baseIndex {
                var more = true
                #if PACKAGES && XFCE
                let overlay = mergedParent
                #endif
                BaseImage.visit(index) { name, child in
                    #if PACKAGES && XFCE
                    if let overlay, Table.access({ $0.diskChild(overlay, name) }) != nil { return true }
                    #endif
                    guard let node = imageChild(name, index: child) else { more = false; return false }
                    more = body(name, node)
                    return more
                }
                #if PACKAGES && XFCE
                if more, let parent = mergedParent {
                    Table.visitDisk(parent) { name, node in
                        more = body(name, node)
                        return more
                    }
                }
                #endif
                #if NATIVE_DISK
                if more {
                    #if PACKAGES && XFCE
                    if NativeDesktop.active && writableParent != nil { return }
                    #endif
                    NativeFiles.visit(index) { name, child in
                        #if !XFCE
                        if NativeFiles.privateAccounts(index, name) { return true }
                        #endif
                        #if PACKAGES && XFCE
                        if index == BaseImage.root && Filesystem.dataMounted && name.equals("data") { return true }
                        if let overlay, Table.access({ $0.diskChild(overlay, name) }) != nil { return true }
                        #endif
                        guard let node = imageChild(name, index: child) else { return false }
                        return body(name, node)
                    }
                }
                #endif
                return
            }
            switch self {
            case .root:
                guard entry("bin", .dir(.bin)), entry("dev", .dir(.dev)), entry("etc", .dir(.etc)),
                      entry("lib", .dir(.lib)), entry("libexec", .dir(.libexec)),
                      entry("rescue", .dir(.rescue)), entry("sbin", .dir(.sbin)),
                      entry("tmp", .dir(.tmp)) else { return }
                _ = entry("usr", .dir(.usr))
            case .usr:
                guard entry("bin", .dir(.usrBin)), entry("lib", .dir(.usrLib)) else { return }
                _ = entry("share", .dir(.usrShare))
            case .usrShare: _ = entry("misc", .dir(.usrMisc))
            case .pts:
                for i in 0..<8 where Pseudoterminal.visible(i) {
                    let name: String = switch i {
                    case 0: "0"
                    case 1: "1"
                    case 2: "2"
                    case 3: "3"
                    case 4: "4"
                    case 5: "5"
                    case 6: "6"
                    default: "7"
                    }
                    if !entry(name, .pty(i, master: false)) { return }
                }
            case .dri:
                #if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
                if KMS.available { _ = entry("card0", .drm) }
                #endif
            case .dev:
                #if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
                if KMS.available && (!entry("dri", .dir(.dri)) || !entry("devctl", .devctl)) { return }
                #endif
                guard entry("pts", .dir(.pts)) else { return }
                #if GRAPHICS && FRAMEBUFFER
                if Framebuffer.available {
                    guard entry("fb0", .framebuffer), entry("sysmouse", .mouse) else { return }
                    #if MULTIUSER
                    // FreeBSD reserves ttyv8 for XDM. Xorg can discover it
                    // by issuing VT_OPENQRY on the syscons /dev/vga alias.
                    guard entry("ttyv8", .video), entry("vga", .video) else { return }
                    #else
                    guard entry("ttyv0", .video) else { return }
                    #endif
                }
                #endif
                #if NETWORK && LOCAL_SOCKETS
                // syslogd's legacy path is a devfs symlink, never a
                // second socket. Follow it through ordinary name lookup.
                guard entry("log", .logLink) else { return }
                #endif
                #if NATIVE_DISK && !XFCE && hasFeature(Embedded)
                guard USBHost.visit({ body($0, .usbDisk($1.unit * 5 + $1.slice, $1.generation)) }) else { return }
                #endif
                guard entry("mem", .memoryDevice(kernel: false)),
                      entry("kmem", .memoryDevice(kernel: true)),
                      entry("md1", .memoryDisk), entry("console", .console), entry("null", .null), entry("random", .random),
                      entry("tty", .tty), entry("ttyu0", .console), entry("urandom", .random) else { return }
                _ = entry("zero", .zero)
            case .rescue:
                // Hard links to the shared, immutable rescue executable.
                guard entry("cat", .binary), entry("echo", .binary), entry("ls", .binary),
                      entry("pwd", .binary), entry("sh", .binary) else { return }
                _ = entry("test", .binary)
            case .tmp, .run, .log, .msgs, .varTmp, .data, .scratch:
                guard let parentIndex = temporaryParent else { return }
                #if PACKAGES && XFCE
                if Table.onDisk(parentIndex) { Table.visitDisk(parentIndex, body); return }
                #endif
                var entries = Table.access { $0.inodes(disk: Table.onDisk(parentIndex)) }
                while let i = entries.next() {
                    // End the borrow before calling the visitor. For
                    // getdirentries it may query a child's permissions.
                    let item = Table.withVolume { volume -> (TemporaryFile.Name, Node)? in
                        guard volume[i].name.count > 0, !volume[i].mountedRoot,
                              volume[i].parent == parentIndex else { return nil }
                        let node: Node = volume[i].isDirectory ? .dir(.scratch(i)) : .temporary(i)
                        return (volume[i].name, node)
                    }
                    if let (name, node) = item, !body(name.bytes.span.extracting(0..<name.count), node) { return }
                }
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
                              withStaticPath({ path.extracting(0..<(i - 1)).equals($0) }) == true else { return true }
                        return body(path.extracting(i..<path.count), .world(index, executable))
                    }
                    if more != true { return }
                }
            }
        }
    }

    // Base-image hard links share an inode. Mutable package files use the
    // original slot after link resolution, pinned across unlink and rename.
    enum ExecutableFile: Equatable {
        case immutable(UInt64), temporary(Int)
        #if NATIVE_DISK
        case detached
        #endif
    }

    private enum Node: Equatable {
        case dir(Directory), motd, binary, console, null, tty, zero, random, memoryDisk
        // FreeBSD libkvm tests for character devices before choosing its
        // live sysctl backend. These handles have no address space.
        #if NATIVE_DISK && !XFCE && hasFeature(Embedded)
        case usbDisk(Int, UInt64)
        #endif
        case memoryDevice(kernel: Bool)
        #if GRAPHICS && FRAMEBUFFER
        case framebuffer, video, mouse, drm, devctl
        #endif
        case world(Int, Bool), temporary(Int), base(Int)
        case revoked(tty: Bool)
        #if NETWORK
        case inet(Int, uid: UInt32, gid: UInt32)
        #if INTERFACES
        case control(Int, uid: UInt32, gid: UInt32)
        #endif
        #endif
        #if NETWORK && LOCAL_SOCKETS
        case local(Int, uid: UInt32, gid: UInt32)
        case logLink
        #endif
        case channel(Int, uid: UInt32, gid: UInt32)
        case jail(UInt64, privileged: Bool) // incarnation and opener privilege
        case process(Int) // scheduler slot pinned by this open description
        case mq(Int)
        case shm(Int)
        case kqueue(Int)
        case ksem(Int)
        case notify(Int, uid: UInt32, gid: UInt32)
        case event(Int, semaphore: Bool)
        case timer(Int)
        case pty(Int, master: Bool)

        var baseIndex: Int? {
            switch self {
            case .base(let index): index
            case .dir(let dir): dir.baseIndex
            default: nil
            }
        }

        var metadata: BaseImage.Metadata? {
            guard let i = baseIndex else { return nil }
            return BaseImage.stat(i)
        }

        var isSymlink: Bool {
            switch self {
            case .base, .temporary: mode & 0o170000 == 0o120000
            #if NETWORK && LOCAL_SOCKETS
            case .logLink: true
            #endif
            default: false
            }
        }

        func readlink(_ address: UInt64, _ count: UInt64) -> ResultCode {
            guard isSymlink, count <= Int.max else { return .error(22) }
            let result = contents { target -> ResultCode in
                let n = min(Int(count), target.count)
                if n == 0 { return .value(0) }
                return UserSpace.write(address, UInt64(n)) { output in
                    for i in 0..<n { output[i] = target[i] }
                } ? .value(UInt64(n)) : .error(14)
            } ?? .error(5)
            if case .value = result { accessed() }
            return result
        }

        func accessed() {
            guard let i = temporaryIndex, !Table.onDisk(i), let now = FileTime.now else { return }
            Table.withVolume { $0[i].times.access = now }
        }

        var inode: UInt64 {
            switch self {
            case .base, .dir(.base): metadata?.inode ?? 0
            case .dir(.root): metadata?.inode ?? Directory.root.inode
            case .dir(let dir): dir.inode
            case .motd: 32
            case .binary: 33
            case .revoked: 0
            case .console: 34
            case .null: 35
            #if NATIVE_DISK && !XFCE && hasFeature(Embedded)
            case .usbDisk(let index, _): 0x100000 + UInt64(index)
            #endif
            case .memoryDisk: SwapDevice.id
            case .memoryDevice(let kernel): kernel ? 45 : 44
            case .tty: 36
            case .zero: 37
            #if GRAPHICS && FRAMEBUFFER
            case .framebuffer: 39
            case .video: 40
            case .mouse: 41
            case .drm: 42
            case .devctl: 46
            #endif
            case .random: 38
            case .world(let index, _): UInt64(64 + index)
            case .temporary(let index): Table.withVolume {
                $0[index].isWhiteout ? 1 : TemporaryFile.inode($0[index].linked ?? index)
            }
            #if NETWORK
            case .inet(let i, _, _): UInt64(384 + i)
            #if INTERFACES
            case .control(let i, _, _): UInt64(448 + i)
            #endif
            #endif
            #if NETWORK && LOCAL_SOCKETS
            case .local(let index, _, _): UInt64(320 + index)
            case .logLink: 43
            #endif
            case .pty(let i, let master): UInt64((master ? 72 : 64) + i)
            case .kqueue(let i): UInt64(1024 + i)
            case .shm(let i): PosixSHM.access { $0.inode(i) }
            case .jail(let ticket, _): ticket & 0xfffff
            case .process, .ksem, .mq: 0
            case .notify(let i, _, _): UInt64(1536 + i)
            case .event(let i, _): UInt64(2048 + i)
            case .timer(let i): Table.access { $0.timers[i]!.inode }
            case .channel(let index, _, _): UInt64(256 + index)
            }
        }

        var directory: Directory? {
            if case .dir(let dir) = self { return dir }
            return nil
        }

        var watchIndex: Int? { temporaryIndex ?? directory?.temporaryParent }

        var temporaryIndex: Int? {
            switch self {
            case .temporary(let i), .dir(.scratch(let i)): i
            default: nil
            }
        }

        var mountReadOnly: Bool {
            guard let i = temporaryIndex else { return false }
            return Table.withVolume { $0[i].readOnly }
        }

        var mount: UInt64 {
            switch self {
            #if GRAPHICS && FRAMEBUFFER
            case .framebuffer, .video, .mouse, .drm, .devctl: 2
            #endif
            #if NATIVE_DISK && !XFCE && hasFeature(Embedded)
            case .usbDisk: 2
            #endif
            case .dir(.dev), .dir(.pts), .dir(.dri), .pty, .console, .null, .tty, .zero, .random, .memoryDisk, .memoryDevice: 2
            case .dir(.data): 4
            #if PACKAGES && XFCE
            case .dir(.base(let index)): Filesystem.dataMounted && DataVolume.localParent(index, merging: true) != nil ? 4 : 1
            #endif
            case .dir(.scratch(let i)), .temporary(let i): Table.onDisk(i) ? 4 : Table.withVolume { $0[i].device }
            case .dir(.tmp), .dir(.run), .dir(.log), .dir(.msgs), .dir(.varTmp): 3
            #if NETWORK
            case .inet: 5
            #if INTERFACES
            case .control: 5
            #endif
            #endif
            #if NETWORK && LOCAL_SOCKETS
            case .local: 5
            case .logLink: 2
            #endif
            case .channel, .jail, .process, .mq, .shm, .kqueue, .ksem, .event, .timer, .notify: 5
            default: 1
            }
        }

        var device: Bool {
            switch self {
            #if GRAPHICS && FRAMEBUFFER
            case .framebuffer, .video, .mouse, .drm, .devctl: true
            #endif
            #if NATIVE_DISK && !XFCE && hasFeature(Embedded)
            case .usbDisk: true
            #endif
            case .pty, .console, .null, .tty, .zero, .random, .memoryDisk, .memoryDevice, .revoked: true
            default: false
            }
        }

        var stream: Bool {
            #if NETWORK
            if case .inet = self { return true }
            #if INTERFACES
            if case .control = self { return true }
            #endif
            #endif
            #if NETWORK && LOCAL_SOCKETS
            if case .local = self { return true }
            #endif
            if case .mq = self { return true }
            if case .jail = self { return true }
            if case .process = self { return true }
            if case .kqueue = self { return true }
            if case .ksem = self { return true }
            if case .event = self { return true }
            if case .timer = self { return true }
            if case .notify = self { return true }
            if case .channel = self { return true }
            return device
        }

        var mode: UInt64 {
            switch self {
            case .base, .dir(.base): metadata?.mode ?? 0
            case .dir(.root): metadata?.mode ?? 0o040555
            case .binary, .world(_, true): 0o100555
            case .motd, .world(_, false): 0o100444
            #if GRAPHICS && FRAMEBUFFER
            case .framebuffer, .video, .mouse, .drm, .devctl: 0o020600
            #endif
            case .revoked: 0
            case .console: Table.access { 0o020000 | $0.terminal.mode }
            case .null, .tty, .zero: 0o020666
            case .random: 0o020644
            #if NATIVE_DISK && !XFCE && hasFeature(Embedded)
            case .usbDisk: 0o020600
            #endif
            case .memoryDisk: 0o020600
            case .memoryDevice: 0o020400
            #if NETWORK
            case .inet: 0o140666
            #if INTERFACES
            case .control: 0o140666
            #endif
            #endif
            #if NETWORK && LOCAL_SOCKETS
            case .local: 0o140666
            case .logLink: 0o120777
            #endif
            case .pty: 0o020600
            case .kqueue, .timer: 0
            case .shm(let i): PosixSHM.access { 0o100000 | $0.mode(i) }
            case .mq(let i): PosixMQ.access { 0o010000 | $0.permissions(i).mode }
            case .jail(let ticket, _): ticket == 0 ? 0o100000 : 0o100700
            case .process(let i): Table.access { $0.processes[i]?.mode ?? 0 }
            case .ksem(let i): Table.access { 0o100000 | $0.semaphores.attributes(i).mode }
            case .notify: 0o100400
            case .event: 0o010000
            case .channel(let index, _, _): Pipes.socketInfo(index)?.mode ?? 0o010000
            case .dir(.tmp), .dir(.varTmp), .dir(.run), .dir(.log), .dir(.msgs):
                0o040000 | (permissions?.mode ?? 0)
            case .dir(.data): 0o040755
            case .dir(.scratch(let i)): Table.withVolume { 0o040000 | $0[i].attributes.mode }
            case .dir: 0o040555
            case .temporary(let index): Table.withVolume { volume in
                let i = volume[index].linked ?? index
                if volume[i].isSymlink { return 0o120000 | volume[i].attributes.mode }
                switch volume[i].special {
                case .fifo: return 0o010000 | volume[i].attributes.mode
                case .device(_, let type): return UInt64(type) | volume[i].attributes.mode
                case .none: break
                }
                if volume[i].isWhiteout { return 0o160000 } // DT_WHT in getdirentries
                #if NETWORK && LOCAL_SOCKETS
                let type: UInt64 = volume[i].socket ? 0o140000 : 0o100000
                #else
                let type: UInt64 = 0o100000
                #endif
                return type | volume[i].attributes.mode
            }
            }
        }

        var permissions: FilePermissions? {
            if case .pty(let i, _) = self {
                return FilePermissions(uid: Pseudoterminal.withPair(i) { $0.uid }, gid: 4, mode: 0o600)
            }
            if self == .console { return Table.access { $0.terminal } }
            if let i = temporaryIndex { return Table.withVolume { $0[i].attributes } }
            if let i = directory?.temporaryParent, i < 0, i != -4 {
                return Table.access { $0.roots[-i - 1] }
            }
            return nil
        }

        #if MAC_BIBA
        var biba: Biba.Level {
            if let i = temporaryIndex { return Table.withVolume { $0[$0[i].linked ?? i].biba } }
            switch self {
            case .null, .zero, .random: return .equal
            default: return .high
            }
        }
        #endif

        var executableFile: ExecutableFile? {
            switch self {
            case .base, .world, .binary: .immutable(inode)
            case .temporary(let i) where Table.onDisk(i): .temporary(i)
            default: nil
            }
        }

        func access(_ requested: UInt64, uid: UInt64, groups: borrowing GroupSet,
                    checkText: Bool = false) -> UInt64? {
            #if MAC_BIBA
            let object = biba, subject = groups.biba.effective
            if requested & 5 != 0 && !object.dominates(subject) { return 13 }
            if requested & 2 != 0 && !subject.dominates(object) { return 13 }
            #endif
            // vn_access runs vn_writechk after the MAC hook and before
            // the mount's write-permission checks. X_OK alone is unaffected.
            if checkText && requested & 2 != 0, let file = executableFile,
               Table.access({ $0.running(file) }) { return 26 } // ETXTBSY
            if requested & 2 != 0 && mountReadOnly { return 30 }
            #if STORAGE
            if requested & 2 != 0 && mount == 4 && Filesystem.dataFailed { return 30 }
            #endif
            if let info = metadata {
                if requested & 2 != 0 && mount != 4 {
                    #if NATIVE_DISK
                    guard let i = baseIndex, NativeFiles.editable(i, directory: directory != nil)
                    else { return 30 }
                    #else
                    return 30 // EROFS
                    #endif
                }
                let file = FilePermissions(uid: info.uid, gid: info.gid, mode: info.mode)
                return file.access(requested, user: uid, groups: groups, directory: directory != nil)
            }
            if let permissions {
                if let i = watchIndex, !Table.onDisk(i) {
                    let acl = Table.access { $0.attributes[acl: i].access }
                    return acl.access(requested, file: permissions, uid: uid, groups: groups, directory: directory != nil)
                }
                return permissions.access(requested, user: uid, groups: groups, directory: directory != nil)
            }
            if self == .dir(.data) { return requested & 2 != 0 && uid != 0 ? 13 : nil }
            #if GRAPHICS && FRAMEBUFFER
            if self == .framebuffer || self == .video || self == .mouse || self == .drm || self == .devctl {
                return requested & 1 != 0 || (requested != 0 && uid != 0) ? 13 : nil
            }
            #endif
            if case .memoryDevice = self, uid != 0 || requested & 3 != 0 { return 13 }
            if self == .memoryDisk && (requested & 1 != 0 || (requested != 0 && uid != 0)) { return 13 }
            if self == .random && requested & 2 != 0 && uid != 0 { return 13 }
            if requested & 2 != 0 && !device { return 30 }
            return requested & 1 != 0 && mode & 1 == 0 ? 13 : nil
        }

        func contents<T>(_ body: (Span<UInt8>) -> T) -> T? {
            switch self {
            case .temporary(let i):
                #if NATIVE_DISK && !STORAGE
                // Capturing the table in a nested closure can materialize
                // an 11 MiB snapshot on an 8 MiB kernel stack. Only retain
                // the length, then borrow the table inside the buffer scope.
                let length = Table.access { $0.volume[i].size }
                if length > Table.volatileCapacity {
                    return UserSpace.withNativeBuffer(UInt64(length)) { buffer -> T? in
                        guard Table.access({ $0.copyTemporary(i, at: 0, into: &buffer) }) else { return nil }
                        return body(buffer.span)
                    } ?? nil
                }
                #endif
                // Borrow in place. The caller only copies into userspace
                // or a private mapping and must not reenter the filesystem.
                return Table.access { table in
                    #if PACKAGES && XFCE
                    if !table.ensureResident(i) { return nil }
                    #endif
                    let start = table.payloadOffset(i)
                    let end = start + table.volume[i].size
                    #if PACKAGES || (hasFeature(Embedded) && !STORAGE)
                    return table.bytes.withBytes(start..<end, body)
                    #else
                    return body(table.bytes.span.extracting(start..<end))
                    #endif
                }
            case .base(let i): return BaseImage.contents(i, body)
            case .binary: return Platform.withRescue(body)
            case .motd: return body(Filesystem.motd.utf8Span.span)
            #if NETWORK && LOCAL_SOCKETS
            case .logLink: return body("/var/run/log".utf8Span.span)
            #endif
            case .world(let index, _): return World.withEntry(index) { _, data in body(data) }
            default: return nil
            }
        }

        // Consume one bounded source span before any write or sleep.
        func window(at offset: Int, count: Int, _ body: (Span<UInt8>) -> ResultCode) -> ResultCode {
            #if PACKAGES && XFCE
            if case .temporary(let i) = self, let result = Table.access({ table -> ResultCode? in
                let size = table.volume[i].size
                guard table.volume[i].extent < 0 && table.direct(i, size) else { return nil }
                return table.disk.window(i, size: size, at: offset, count: count, body)
            }) { return result }
            #elseif NATIVE_DISK && !STORAGE
            if case .temporary(let i) = self {
                return Table.access { table in
                    let length = table.volume[i].size
                    guard offset < length, count > 0 else { return .value(0) }
                    let n = min(length - offset, count)
                    if offset >= Table.volatileCapacity {
                        return table.tails[i].withChunk(at: offset - Table.volatileCapacity, count: n, body) ?? .error(5)
                    }
                    let start = table.payloadOffset(i) + offset
                    return table.bytes.withBytes(start..<(start + min(n, Table.volatileCapacity - offset)), body)
                }
            }
            #endif
            return contents { bytes -> ResultCode in
                guard offset < bytes.count else { return .value(0) }
                let end = offset + min(count, bytes.count - offset)
                return body(bytes.extracting(offset..<end))
            } ?? .error(5)
        }

        var size: UInt64 {
            if case .shm(let i) = self { return PosixSHM.access { $0.length(i) } }
            if let info = metadata { return info.size }
            if case .dir(let dir) = self {
                #if PACKAGES && XFCE
                if let parent = dir.temporaryParent, Table.onDisk(parent) {
                    let bytes = Table.access { $0.childCounts(parent).bytes }
                    return UInt64(Filesystem.recordSize(1) + Filesystem.recordSize(2) + Int(bytes))
                }
                #endif
                var total: UInt64 = 0
                dir.visit { name, _ in
                    total += UInt64(Filesystem.recordSize(name.count))
                    return true
                }
                return total
            }
            #if NETWORK
            if case .inet(let i, _, _) = self { return Network.count(i) }
            #if INTERFACES
            if case .control(let i, _, _) = self { return Interfaces.count(i) }
            #endif
            #endif
            #if NETWORK && LOCAL_SOCKETS
            if case .local(let i, _, _) = self { return Table.access { $0.local.count(i) } }
            #endif
            if case .notify(let i, _, _) = self { return Table.access { $0.notify.queues[i].bytes } }
            if case .channel(let i, _, _) = self { return Pipes.count(i) }
            if case .temporary(let i) = self { return Table.withVolume { UInt64($0[i].size) } }
            return contents { UInt64($0.count) } ?? 0
        }

        func stat(_ address: UInt64) -> ResultCode {
            if case .revoked = self { return .error(9) }
            if case .shm(let i) = self { return PosixSHM.access { $0.stat(i, address) } }
            if case .mq(let i) = self { return PosixMQ.access { $0.stat(i, address) } }
            if case .process(let i) = self {
                guard let description = Table.access({ $0.processes[i] }) else { return .error(9) }
                return description.stat(address)
            }
            if case .timer(let i) = self {
                return Table.access { $0.timers[i]!.stat(address, links: $0.files[i]!.references) }
            }
            if case .ksem(let i) = self { return Table.access { $0.semaphores.stat(i, address) } }
            let length = size
            var links: UInt64 = self == .binary ? 6 : directory?.links ?? 1
            var owner: UInt64 = 0
            var group: UInt64 = 0
            var deviceID = Filesystem.publicMount(mount)
            var ioSize: UInt64 = 4096
            var blocks = (length + 511) / 512
            #if NETWORK
            switch self {
            #if INTERFACES
            case .control(_, let uid, let gid):
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                deviceID = .max
                ioSize = 16384
                blocks = 0
            #endif
            #if NETWORK && LOCAL_SOCKETS
            case .local(_, let uid, let gid):
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                deviceID = .max
                ioSize = 16384
                blocks = 0
            #endif
            case .inet(_, let uid, let gid):
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                deviceID = .max
                ioSize = 16384
                blocks = 0
            default: break
            }
            #endif
            if case .channel(let i, let uid, let gid) = self {
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                if let socket = Pipes.socketInfo(i) {
                    deviceID = .max // NODEV
                    ioSize = socket.capacity
                    blocks = 0
                } else {
                    blocks = (length + 4095) / 4096
                }
            }
            if case .notify(let i, let uid, let gid) = self {
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                blocks = Table.access { UInt64($0.notify.queues[i].count) }
                ioSize = 272
            }
            if self == .random || self == .console { links = 2 }
            #if GRAPHICS && FRAMEBUFFER && MULTIUSER
            if self == .video { links = 2 }
            #endif
            if case .temporary(let index) = self {
                links = Table.withVolume { volume in
                    let file = volume[index]
                    #if NATIVE_DISK && PACKAGES && XFCE
                    if let count = NativeDesktop.allocatedBlocks(index, file) { blocks = count }
                    #endif
                    return UInt64(file.links)
                }
            } else if let i = temporaryIndex, Table.withVolume({ $0[i].name.count }) == 0 {
                links = 0
            }
            let info = metadata
            #if NATIVE_DISK
            if let count = info?.allocatedBlocks { blocks = count }
            #endif
            let attributes = permissions
            let local = temporaryIndex.map { index in
                Table.withVolume { ($0[index].times, $0[index].userFlags) }
            }
            return UserSpace.write(address, 224) { data in // sys/sys/stat.h
                data.update(repeating: 0)
                if case .jail = self {
                    data.put(8, inode)
                    data.put(24, mode, width: 2)
                    return
                }
                if case .event = self { data.put(24, mode, width: 2); return }
                data.put(0, deviceID) // st_dev
                data.put(8, inode)
                data.put(16, info?.links ?? links)
                data.put(24, mode, width: 2)
                data.put(28, info?.uid ?? attributes?.uid ?? owner, width: 4)
                data.put(32, info?.gid ?? attributes?.gid ?? group, width: 4)
                if device { data.put(40, inode) }  // st_rdev
                else if case .temporary(let index) = self,
                        case .device(let number, _) = Table.withVolume({ $0[index].special }) {
                    data.put(40, number)
                }
                if let (times, flags) = local {
                    data.put(132, UInt64(flags), width: 4) // st_flags
                    times.access.store(&data, at: 48)
                    times.modified.store(&data, at: 64)
                    times.changed.store(&data, at: 80)
                    times.birth.store(&data, at: 96)
                } else if let info {
                    data.put(64, info.mtime)
                    #if NATIVE_DISK
                    data.put(48, info.atime)
                    data.put(56, info.atimeNanos)
                    data.put(72, info.mtimeNanos)
                    #endif
                }
                data.put(112, length)
                data.put(120, blocks)
                data.put(128, ioSize, width: 4)
            } ? .value(0) : .error(14)
        }

        // Collect every vnode/UFS value before borrowing a user copyout
        // buffer. The resulting encoder touches only its own scalar fields.
        struct StatFields {
            let kind: UInt8 // 1: jail, 2: event, 0: ordinary
            let deviceID, inode, links, mode, uid, gid, rdev: UInt64
            let length, blocks, ioSize: UInt64
            let info: BaseImage.Metadata?
            let local: (FileTimes, UInt16)?

            func encode(into data: inout MutableSpan<UInt8>) {
                data.update(repeating: 0) // sys/sys/stat.h
                if kind == 1 {
                    data.put(8, inode)
                    data.put(24, mode, width: 2)
                    return
                }
                if kind == 2 { data.put(24, mode, width: 2); return }
                data.put(0, deviceID) // st_dev
                data.put(8, inode)
                data.put(16, links)
                data.put(24, mode, width: 2)
                data.put(28, uid, width: 4)
                data.put(32, gid, width: 4)
                data.put(40, rdev)
                if let (times, flags) = local {
                    data.put(132, UInt64(flags), width: 4) // st_flags
                    times.access.store(&data, at: 48)
                    times.modified.store(&data, at: 64)
                    times.changed.store(&data, at: 80)
                    times.birth.store(&data, at: 96)
                } else if let info {
                    data.put(64, info.mtime)
                    #if NATIVE_DISK
                    data.put(48, info.atime)
                    data.put(56, info.atimeNanos)
                    data.put(72, info.mtimeNanos)
                    #endif
                }
                data.put(112, length)
                data.put(120, blocks)
                data.put(128, ioSize, width: 4)
            }
        }

        func statFields() -> StatFields {
            let length = size
            var links: UInt64 = self == .binary ? 6 : directory?.links ?? 1
            var owner: UInt64 = 0
            var group: UInt64 = 0
            var deviceID = Filesystem.publicMount(mount)
            var ioSize: UInt64 = 4096
            var blocks = (length + 511) / 512
            #if NETWORK
            switch self {
            #if INTERFACES
            case .control(_, let uid, let gid):
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                deviceID = .max
                ioSize = 16384
                blocks = 0
            #endif
            #if NETWORK && LOCAL_SOCKETS
            case .local(_, let uid, let gid):
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                deviceID = .max
                ioSize = 16384
                blocks = 0
            #endif
            case .inet(_, let uid, let gid):
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                deviceID = .max
                ioSize = 16384
                blocks = 0
            default: break
            }
            #endif
            if case .channel(let i, let uid, let gid) = self {
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                if let socket = Pipes.socketInfo(i) {
                    deviceID = .max // NODEV
                    ioSize = socket.capacity
                    blocks = 0
                } else {
                    blocks = (length + 4095) / 4096
                }
            }
            if case .notify(let i, let uid, let gid) = self {
                links = 0
                owner = UInt64(uid)
                group = UInt64(gid)
                blocks = Table.access { UInt64($0.notify.queues[i].count) }
                ioSize = 272
            }
            if self == .random || self == .console { links = 2 }
            #if GRAPHICS && FRAMEBUFFER && MULTIUSER
            if self == .video { links = 2 }
            #endif
            if case .temporary(let index) = self {
                links = Table.withVolume { volume in
                    let file = volume[index]
                    #if NATIVE_DISK && PACKAGES && XFCE
                    if let count = NativeDesktop.allocatedBlocks(index, file) { blocks = count }
                    #endif
                    return UInt64(file.links)
                }
            } else if let i = temporaryIndex, Table.withVolume({ $0[i].name.count }) == 0 {
                links = 0
            }
            let info = metadata
            #if NATIVE_DISK
            if let count = info?.allocatedBlocks { blocks = count }
            #endif
            let attributes = permissions
            let local = temporaryIndex.map { index in
                Table.withVolume { ($0[index].times, $0[index].userFlags) }
            }
            let rdev: UInt64
            if device { rdev = inode }
            else if case .temporary(let index) = self,
                    case .device(let number, _) = Table.withVolume({ $0[index].special }) {
                rdev = number
            } else { rdev = 0 }
            let kind: UInt8
            if case .jail = self { kind = 1 }
            else if case .event = self { kind = 2 }
            else { kind = 0 }
            return StatFields(kind: kind, deviceID: deviceID, inode: inode,
                              links: info?.links ?? links, mode: mode,
                              uid: info?.uid ?? attributes?.uid ?? owner,
                              gid: info?.gid ?? attributes?.gid ?? group,
                              rdev: rdev, length: length, blocks: blocks,
                              ioSize: ioSize, info: info, local: local)
        }
    }

    // flock(2) keys locks by vnode, with the open description as owner.
    // Resolve identity before borrowing the table. A temporary node's inode
    // lookup can itself borrow the volume to follow a hard link.
    private struct AdvisoryLock {
        let mount: UInt64
        let inode: UInt64
        let exclusive: Bool

        init?(_ node: Node, exclusive: Bool) {
            if case .ksem = node { return nil }
            guard node.mode & 0o170000 == 0o100000 else { return nil }
            self.mount = node.mount
            self.inode = node.inode
            self.exclusive = exclusive
        }
    }

    // POSIX record locks are process-owned, independent of flock and of
    // open file descriptions. Ranges are half open. Int64.max + 1 marks
    // a zero-length request extending to the maximum possible file size.
    private struct RecordLock {
        let file: AdvisoryLock
        let pid: UInt64
        var start: UInt64, end: UInt64

        func matches(_ other: AdvisoryLock) -> Bool {
            file.mount == other.mount && file.inode == other.inode
        }
    }

    private struct Records {
        typealias Set = InlineArray<128, RecordLock?>
        var held = Set(repeating: nil)

        mutating func close(_ file: AdvisoryLock, owner: UInt64) {
            for i in 0..<held.count where held[i]?.pid == owner && held[i]?.matches(file) == true {
                held[i] = nil
            }
        }

        mutating func append(_ item: RecordLock, _ count: inout Int) -> Bool {
            guard count < held.count else { return false }
            held[count] = item
            count += 1
            return true
        }

        mutating func apply(_ request: RecordLock, command: UInt64, unlock: Bool,
                            address: UInt64) -> ResultCode {
            var blocked: RecordLock?
            if !unlock {
                for i in 0..<held.count {
                    guard let old = held[i], old.pid != request.pid, old.matches(request.file),
                          old.file.exclusive || request.file.exclusive,
                          old.start < request.end, request.start < old.end else { continue }
                    if command != 11 { return .error(35) } // EAGAIN
                    if old.start < (blocked?.start ?? .max) { blocked = old }
                }
            }
            if command == 11 { // F_GETLK
                return UserSpace.write(address, 32) { bytes in
                    if let b = blocked {
                        bytes.put(0, b.start)
                        bytes.put(8, b.end > Int64.max ? 0 : b.end - b.start)
                        bytes.put(16, b.pid, width: 4)
                        bytes.put(20, b.file.exclusive ? 3 : 1, width: 2)
                        bytes.put(22, 0, width: 2)
                        bytes.put(24, 0, width: 4)
                    } else {
                        bytes.put(20, 2, width: 2) // F_UNLCK
                    }
                } ? .value(0) : .error(14)
            }

            // Construct the new set before publishing. Splitting an existing
            // lock can need space even on unlock. ENOLCK leaves it intact.
            var updated = Records()
            var count = 0
            var pending = request
            for i in 0..<held.count {
                guard let old = held[i] else { continue }
                if old.pid != request.pid || !old.matches(request.file) ||
                    old.end < request.start || request.end < old.start {
                    if !updated.append(old, &count) { return .error(77) }
                    continue
                }
                if !unlock && old.file.exclusive == request.file.exclusive {
                    pending.start = min(old.start, pending.start)
                    pending.end = max(old.end, pending.end)
                    continue
                }
                if old.start < request.start {
                    var left = old
                    left.end = request.start
                    if !updated.append(left, &count) { return .error(77) }
                }
                if old.end > request.end {
                    var right = old
                    right.start = request.end
                    if !updated.append(right, &count) { return .error(77) }
                }
            }
            if !unlock && !updated.append(pending, &count) { return .error(77) }
            held = updated.held
            return .value(0)
        }
    }

    private var recordOwner: UInt64 = 0

    mutating func recordLock(_ r: UserFrame, owner: UInt64) -> ResultCode {
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        guard let (rawStart, rawLength, flags) = UserSpace.read(r.x2, 32, { bytes in
            (Self.fileWord(bytes, 0), Self.fileWord(bytes, 8), Self.fileWord(bytes, 16))
        }) else { return .error(14) }
        guard fd >= 0 && fd < descriptors.count, let handle = descriptors[fd],
              let file = Table.file(handle.slot) else { return .error(9) }
        guard !file.pathOnly else { return .error(9) }
        let type = (flags >> 32) & 0xffff
        guard (1...3).contains(type) else { return .error(22) }
        guard let key = AdvisoryLock(file.node, exclusive: type == 3) else { return .error(9) }
        if r.x1 != 11 && ((type == 1 && !file.readable) || (type == 3 && file.flags & 3 == 0)) {
            return .error(9)
        }
        let origin: Int64
        switch flags >> 48 {
        case 0: origin = 0
        case 1: origin = Int64(file.offset)
        case 2: origin = Int64(file.node.size)
        default: return .error(22)
        }
        let (offset, overflow) = origin.addingReportingOverflow(Int64(bitPattern: rawStart))
        guard !overflow else { return .error(84) }
        guard offset >= 0 else { return .error(22) }
        var start = UInt64(offset)
        var end = UInt64(Int64.max) + 1
        let length = Int64(bitPattern: rawLength)
        if length < 0 {
            guard start >= length.magnitude else { return .error(22) }
            end = start
            start -= length.magnitude
        } else if length > 0 {
            guard rawLength <= end - start else { return .error(84) }
            end = start + rawLength
        }
        let request = RecordLock(file: key, pid: owner, start: start, end: end)
        if type != 2 && r.x1 != 11 { recordOwner = owner }
        return Table.access { $0.records.apply(request, command: r.x1, unlock: type == 2, address: r.x2) }
    }

    // A descriptor belongs to one table. Its open file description
    // (including offset and status flags) survives dup and fork by reference.
    private struct File {
        var node: Node
        var flags: UInt32
        // Identifies one open description, not an fd or a reusable table slot.
        // dup and fork retain this value; a new open receives a new one.
        let descriptionID: UInt64
        #if NATIVE_DISK
        var nativeIncarnation: UInt64 = 0
        #endif
        // O_SEARCH and O_EXEC are the same bit. Neither grants read
        // access even though O_ACCMODE alone looks like O_RDONLY.
        var pathOnly: Bool { flags & Filesystem.pathFlag != 0 }
        var readable: Bool { !pathOnly && flags & 0x40000 == 0 && flags & 3 != 1 }
        // FKQALLOWED reuses O_RESOLVE_BENEATH internally after lookup.
        var pathEvents: Bool { flags & 0x0080_0000 != 0 }
        var fifo: Pipes.FIFO?
        var stream: Bool { fifo != nil || node.stream }
        var jailOwner = false
        var processDaemon = false
        var offset = 0
        var references = 1
        var chargeUID: UInt32 = 0
        var lock: AdvisoryLock?
        // eventfd belongs to the shared open description across dup and fork.
        var counter: UInt64 = 0
        var eventRevision: UInt64 = 0
    }

    private struct Descriptor {
        var capability: Capability
        private let index: UInt16
        var closeOnExec: Bool
        var closeOnFork: Bool

        // The shared table has at most 768 entries. Preserve Int for all
        // indexing and narrow only a kernel-allocated slot, never a user fd.
        var slot: Int { Int(index) }

        init(slot: Int, capability: Capability = Capability(), closeOnExec: Bool, closeOnFork: Bool = false) {
            self.capability = capability
            index = UInt16(slot)
            self.closeOnExec = closeOnExec
            self.closeOnFork = closeOnFork
        }
    }

    #if !hasFeature(Embedded)
    static var descriptorStride: Int { MemoryLayout<Descriptor?>.stride }
    #endif

    private struct ProcessDescription {
        var opens = 1
        let start = FileTime.now ?? FileTime()
        var uid: UInt64, gid: UInt64
        var exited = false
        var mode: UInt64 { exited ? 0o100000 : 0o100700 }

        func stat(_ address: UInt64) -> ResultCode {
            UserSpace.write(address, 224) { b in
                b.update(repeating: 0)
                b.put(24, mode, width: 2)
                b.put(28, uid, width: 4)
                b.put(32, gid, width: 4)
                start.store(&b, at: 48)
                start.store(&b, at: 64)
                start.store(&b, at: 80)
                start.store(&b, at: 96)
            } ? .value(0) : .error(14)
        }
    }

    private struct Table {
        var mounts = InlineArray<8, Mounted?>(repeating: nil)
        var live: UInt64 = 0
        var nextMount: UInt64 = 6
        #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
        var fat = InlineArray<8, USBFAT?>(repeating: nil)

        func busy(_ disk: USBMedia) -> Bool {
            for i in 0..<fat.count where fat[i]?.disk.generation == disk.generation { return true }
            return false
        }

        func fatIndex(_ inode: Int) -> Int? {
            guard inode >= 0, volume[inode].device >= 6 else { return nil }
            for k in 0..<fat.count where fat[k] != nil && mounts.span[k]?.id == volume[inode].device {
                return k
            }
            return nil
        }

        func ready(_ k: Int) -> Bool {
            guard let fs = fat[k], !fs.failed else { return false }
            let disk = fs.disk
            return USBHost.media(disk.unit * 5 + disk.slice, generation: disk.generation) == disk
        }

        mutating func attachFAT(_ k: Int, disk: USBMedia) -> Bool {
            guard var fs = USBFAT(disk), let mount = mounts[k] else { return false }
            let geometry = fs
            let ok = fs.load { entry, name in
                var free: Int?
                for i in 0..<volume.count {
                    if let other = volume[i].fatEntry, volume[i].device == mount.id {
                        guard !geometry.overlaps(entry, other) else { return false }
                        if volume[i].name.count == name.count {
                            var same = true
                            for j in 0..<name.count where name[j] != volume[i].name.bytes[j] { same = false }
                            if same { return false }
                        }
                    } else if free == nil && volume[i].reusable(i) { free = i }
                }
                guard let i = free else { return false }
                attributes.clear(i)
                volume[i] = TemporaryFile()
                volume[i].device = mount.id
                volume[i].parent = mount.index
                volume[i].name = TemporaryFile.Name(name)
                volume[i].fatEntry = entry
                volume[i].size = entry.size
                volume[i].readOnly = mount.request.readOnly || entry.protected
                volume[i].attributes = FilePermissions(uid: mount.request.uid ?? 0, gid: mount.request.gid ?? 0,
                                                       mode: (mount.request.fileMask ?? 0o644) & (entry.protected ? 0o444 : 0o666))
                return geometry.contents(entry) { offset, data in
                    storeTemporary(i, data, at: offset)
                }
            }
            guard ok else { return false }
            fat[k] = fs
            return true
        }

        // Publish new bytes to readers only once the disk update succeeds.
        mutating func updateFAT(_ i: Int, size: Int, input: Span<UInt8>, offset: Int) -> ResultCode? {
            guard var entry = volume[i].fatEntry, let k = fatIndex(i) else { return nil }
            guard !volume[i].readOnly else { return .error(30) }
            guard ready(k) else { return .error(6) }
            guard size <= Self.volatileCapacity else { return .error(27) }
            if entry.size == size && input.isEmpty { return .value(0) }
            var data = InlineArray<65536, UInt8>(repeating: 0)
            let start = payloadOffset(i)
            let n = min(entry.size, size)
            bytes.withBytes(start..<(start + n)) { source in
                for j in 0..<n { data[j] = source[j] }
            }
            for j in 0..<input.count { data[offset + j] = input[j] }
            let new = data.span.extracting(0..<size)
            guard fat[k]!.replace(&entry, bytes: new) else { return .error(fat[k]!.failed ? 5 : 28) }
            volume[i].fatEntry = entry
            volume[i].size = size
            storeTemporary(i, new, at: 0)
            modified(i)
            return .value(UInt64(input.count))
        }
        #endif
        private var nextDescriptionID: UInt64 = 1

        mutating func freshDescriptionID() -> UInt64 {
            // Wrapping would let an old worker snapshot name a new open.
            precondition(nextDescriptionID != .max)
            defer { nextDescriptionID += 1 }
            return nextDescriptionID
        }

        #if XFCE
        static let volatileCapacity = 131072
        #else
        static let volatileCapacity = 65536
        #endif

        static func onDisk(_ index: Int) -> Bool {
            #if PACKAGES && XFCE
            return index == -4 || index <= -7 || DataVolume.slots.contains(index)
            #elseif STORAGE
            return index == -4 || DataVolume.slots.contains(index)
            #else
            return false
            #endif
        }

        // Volatile slots straddle the persistent range. Skip it in one
        // step, even when a package disk has over 100,000 reserved slots.
        struct InodeCursor {
            var position = 0
            let limit: Int
            var skip = 0..<0

            mutating func next() -> Int? {
                if position == skip.lowerBound { position = skip.upperBound }
                guard position < limit else { return nil }
                defer { position += 1 }
                return position
            }
        }

        #if PACKAGES && XFCE
        // Do not scan unused tmpfs capacity on every path lookup.
        private var temporaryEnd = 0

        mutating func trimTemporary() {
            let disk = DataVolume.slots
            while temporaryEnd > 0 {
                if temporaryEnd == disk.upperBound { temporaryEnd = disk.lowerBound }
                let i = temporaryEnd - 1
                if !volume[i].reusable(i) { break }
                temporaryEnd = i
            }
        }
        #endif
        func inodes(disk persistent: Bool = false, creating: Bool = false) -> InodeCursor {
            #if STORAGE
            if persistent {
                #if PACKAGES && XFCE
                let range = creating ? firstVacant..<DataVolume.slots.upperBound : disk.active
                #else
                let range = DataVolume.slots
                #endif
                return InodeCursor(position: range.lowerBound, limit: range.upperBound)
            }
            #if PACKAGES && XFCE
            return InodeCursor(limit: creating ? volume.count : temporaryEnd, skip: DataVolume.slots)
            #else
            return InodeCursor(limit: volume.count, skip: DataVolume.slots)
            #endif
            #else
            return InodeCursor(limit: volume.count)
            #endif
        }

        #if STORAGE
        static let diskCapacity = DataVolume.slotBytes
        #else
        static let diskCapacity = 65536
        #endif
        static func capacity(_ index: Int) -> Int {
            #if PACKAGES && XFCE
            return onDisk(index) ? DataVolume.maxFileSize : DataVolume.capacity
            #elseif NATIVE_DISK && !STORAGE
            return volatileCapacity + FrameAllocator.capacity * 4096
            #else
            return onDisk(index) ? diskCapacity : volatileCapacity
            #endif
        }

        func payloadOffset(_ index: Int) -> Int {
            #if PACKAGES && XFCE
            return PackagePayload.offset(volume[index].backing(index))
            #elseif PACKAGES
            return Self.onDisk(index) ? DataVolume.offset(index) : index * Self.volatileCapacity
            #elseif XFCE && STORAGE
            // Skip the persistent slot range when numbering volatile payloads.
            let disk = DataVolume.slots
            if disk.contains(index) { return index * 65536 }
            let ordinal = index < disk.lowerBound ? index : index - disk.count
            return disk.upperBound * 65536 + ordinal * Self.volatileCapacity
            #else
            return index * Self.volatileCapacity
            #endif
        }

        #if STORAGE
        typealias Volume = DataVolume.Files
        var disk = DataVolume()
        #if PACKAGES
        var bytes = PackagePayload()
        var failed = false
        var shellList: (image: Int, slot: Int)?

        // Keep /etc itself read-only, including removal and renaming.
        // Seed the regular file from the actual release once, including
        // on older disks. A full disk leaves the original file visible.
        mutating func mountShellList() {
            let name = "shells".utf8Span.span
            guard let dir = BaseImage.lookup(BaseImage.root, "etc".utf8Span.span),
                  let image = BaseImage.lookup(dir, name),
                  let info = BaseImage.stat(image), info.mode == 0o100644,
                  info.size <= DataVolume.slotBytes else { return }
            let parent = -7 - dir
            var free: Int?
            #if XFCE
            // Only the first slot beyond the active prefix can be needed.
            let range = disk.active.lowerBound..<min(disk.active.upperBound + 1, DataVolume.slots.upperBound)
            #else
            let range = DataVolume.slots
            #endif
            for i in range {
                if volume[i].parent == parent,
                   volume[i].name.bytes.span.extracting(0..<volume[i].name.count).equals("shells") {
                    shellList = (image, i)
                    return
                }
                if free == nil && volume[i].name.count == 0 { free = i }
            }
            guard let i = free else { return }
            #if NATIVE_DISK && XFCE
            if NativeDesktop.active && !NativeDesktop.reserve(i) { return }
            #endif
            let size = Int(info.size)
            #if XFCE
            guard reserve(i, size) == nil else { return }
            #endif
            let offset = payloadOffset(i)
            _ = BaseImage.contents(image) { contents in
                for j in 0..<size { bytes[offset + j] = contents[j] }
            }
            let time = FileTime(seconds: info.mtime)
            volume[i].times = FileTimes(access: time, modified: time, changed: time, birth: time)
            volume[i].attributes = FilePermissions(uid: info.uid, gid: info.gid, mode: info.mode & 0o777)
            volume[i].parent = parent
            volume[i].name = TemporaryFile.Name(name)
            volume[i].size = size
            changed(i, payload: true)
            shellList = (image, i)
        }

        // Batch package extraction and SQLite writes until a durability
        // barrier. Failure leaves the previous bank available on cold boot.
        private mutating func snapshot(_ index: Int, payload: Bool) { disk.changed(index) }

        // Batched writes have no per-operation I/O to complete. Returning
        // a latched failure here would turn unrelated syscalls into EIO,
        // including console writes and even the reboot dispatch.
        func commitPending() -> Bool { true }

        mutating func flush() -> Bool {
            releaseMappedQuotas()
            // Include a mapping removed since the previous barrier, and
            // every live mapping that could still acquire write access.
            #if XFCE
            disk.collectMappings()
            #else
            for i in DataVolume.slots where UserSpace.needsFileSync(volume[i].backing(i)) { disk.changed(i) }
            #endif
            guard !failed && disk.commit(volume, bytes) else { failed = true; return false }
            return true
        }
        #else
        var bytes = DataVolume.Payload(repeating: 0)
        // One operation can rename two entries or write one payload.
        // Keep rollback state in the table, never on a caller's stack.
        var failed = false
        private var savedVolume = Volume(repeating: TemporaryFile())
        private var savedIndex: Int?
        private var savedBytes = InlineArray<65536, UInt8>(repeating: 0)

        private mutating func snapshot(_ index: Int, payload: Bool) {
            if !disk.dirty {
                savedVolume = volume
                disk.dirty = true
            }
            if payload && savedIndex == nil {
                savedIndex = index
                let start = payloadOffset(index)
                for j in 0..<savedVolume[index].size { savedBytes[j] = bytes[start + j] }
            }
        }

        mutating func commitPending() -> Bool {
            guard disk.dirty else { return true }
            defer { savedIndex = nil }
            if !failed && disk.commit(volume, bytes) { return true }
            if let i = savedIndex {
                let start = payloadOffset(i)
                for j in 0..<savedVolume[i].size { bytes[start + j] = savedBytes[j] }
            }
            volume = savedVolume
            disk.dirty = false
            failed = true
            return false
        }
        #endif
        #elseif XFCE
        typealias Volume = InlineArray<128, TemporaryFile>
        #if hasFeature(Embedded)
        var bytes = VolatilePayload()
        #else
        var bytes = InlineArray<16777216, UInt8>(repeating: 0)
        #endif
        #elseif NATIVE_DISK
        // Socket paths, Xauth, font caches and per-session directories
        // share the volatile namespace with the ordinary rc services.
        typealias VolatileSlots<T> = InlineArray<128, T>
        typealias Volume = VolatileSlots<TemporaryFile>
        #if hasFeature(Embedded)
        var bytes = VolatilePayload()
        #else
        var bytes = InlineArray<8388608, UInt8>(repeating: 0)
        #endif
        #else
        typealias Volume = InlineArray<32, TemporaryFile>
        #if hasFeature(Embedded)
        var bytes = VolatilePayload()
        #else
        var bytes = InlineArray<2097152, UInt8>(repeating: 0)
        #endif
        #endif

        #if NATIVE_DISK && !STORAGE
        // Keep small console tmpfs files inline. Each inode owns the pages
        // beyond that prefix, including while unlinked but still open.
        var tails = VolatileSlots<UserSpace.SharedPages>(repeating: UserSpace.SharedPages())

        mutating func releaseUnused(_ i: Int) {
            if volume[i].links == 0 && volume[i].opens == 0 { tails[i].destroy() }
        }

        mutating func resizeTail(_ i: Int, to length: Int) -> Bool {
            let extra = max(0, length - Self.volatileCapacity)
            guard tails[i].resize((extra + 4095) / 4096) else { return false }
            // Newly allocated frames are zeroed. Also discard the old
            // suffix of a partially retained frame after a truncate.
            if length < volume[i].size && extra % 4096 != 0 { tails[i].clearTail(from: extra) }
            return true
        }

        func copyTemporary(_ i: Int, at offset: Int, into output: inout MutableSpan<UInt8>) -> Bool {
            let prefix = Self.volatileCapacity
            guard offset >= 0, output.count <= volume[i].size - offset else { return false }
            let head = min(output.count, max(0, prefix - offset))
            let start = payloadOffset(i) + offset
            if head != 0 {
                bytes.withBytes(start..<(start + head)) { source in
                    for j in 0..<head { output[j] = source[j] }
                }
            }
            var done = head
            while done < output.count {
                guard let n = tails[i].withChunk(at: offset + done - prefix, count: output.count - done, { chunk in
                    for j in 0..<chunk.count { output[done + j] = chunk[j] }
                    return chunk.count
                }) else { return false }
                done += n
            }
            return true
        }

        mutating func storeTemporary(_ i: Int, _ input: Span<UInt8>, at offset: Int) {
            let prefix = Self.volatileCapacity
            let head = min(input.count, max(0, prefix - offset))
            let start = payloadOffset(i) + offset
            if head != 0 { bytes.store(input.extracting(0..<head), at: start) }
            var done = head
            while done < input.count {
                let at = offset + done - prefix
                let n = min(input.count - done, 4096 - at % 4096)
                let ok = tails[i].writeChunk(at: at, bytes: input.extracting(done..<(done + n)))
                precondition(ok)
                done += n
            }
        }
        #endif

        mutating func changed(_ index: Int, payload: Bool = false) {
            #if STORAGE
            if Self.onDisk(index) { snapshot(index, payload: payload) }
            #endif
        }

        static func edit<T>(_ index: Int, changingName: Bool = false, replacing: Int? = nil,
                            _ body: (inout Volume) -> T) -> T {
            access { table in
                #if PACKAGES
                if let old = replacing, table.disk.accounting && onDisk(index),
                   table.volume[old].linked == nil && table.volume[old].links == 1 && table.volume[old].opens == 0 {
                    table.retire(old)
                }
                #endif
                table.changed(index)
                if !onDisk(index), let now = FileTime.now {
                    table.volume[index].times.changed = now
                }
                #if PACKAGES && XFCE
                if changingName && onDisk(index) {
                    table.removeName(index, freeing: false)
                    if let replacing { table.removeName(replacing) }
                    let result = body(&table.volume)
                    if let replacing { table.promoteLink(replacing) }
                    if table.volume[index].name.count > 0 { table.insertName(index) }
                    else {
                        table.firstVacant = min(table.firstVacant, index)
                        table.promoteLink(index)
                    }
                    return result
                }
                defer { if changingName { table.trimTemporary() } }
                #elseif NATIVE_DISK && !STORAGE
                // Unlink or rename can remove the final alias of either inode.
                let original = table.volume[index].linked ?? index
                let victim = replacing.map { table.volume[$0].linked ?? $0 }
                defer {
                    if changingName {
                        table.releaseUnused(original)
                        if let victim { table.releaseUnused(victim) }
                    }
                }
                #endif
                return body(&table.volume)
            }
        }
        // /dev/console and /dev/ttyu0 name the same serial device.
        var terminal = FilePermissions()
        var serialGeneration: UInt64 = 0
        var serialSize: UInt64 = 24 | (80 << 16)
        var resizedGroup: UInt64?
        var randomInput: UInt64 = 0
        private var runtimeMounted = false
        private var logMounted = false
        private var varTmpMounted = false
        #if PACKAGES && XFCE && hasFeature(Embedded)
        var volume = Volume()
        #else
        var volume = Volume(repeating: TemporaryFile())
        #endif
        var nextHandle: UInt64 = 0
        var notify = Inotify()
        var semaphores = Ksem()
        var attributes = ExtendedAttributes()
        // Negative temporary parent IDs for /tmp, run, var/tmp, (disk), log and msgs.
        var roots: InlineArray<6, FilePermissions> = [
            .init(mode: 0o1777), .init(mode: 0o755), .init(mode: 0o1777),
            .init(), .init(mode: 0o755), .init(mode: 0o755),
        ]

        mutating func moving(_ index: Int, to parent: Int, name: TemporaryFile.Name) {
            let dir = volume[index].isDirectory
            let cookie = notify.nextCookie()
            let inode = volume[index].linked ?? index
            notify.send(inode, Inotify.moveSelf, directory: dir)
            notify.send(volume[index].parent, Inotify.movedFrom,
                        directory: dir, name: volume[index].name, cookie: cookie)
            notify.send(parent, Inotify.movedTo, directory: dir, name: name, cookie: cookie)
        }

        // Record the inode event and a named event for each linked parent.
        // A detached slot has no directory through which to deliver events.
        mutating func report(_ index: Int, _ event: UInt32) {
            guard notify.active != 0, !Self.onDisk(index) else { return }
            let directory = index < 0 || volume[index].isDirectory
            notify.send(index, event, directory: directory)
            if index < 0 { return }
            if volume[index].name.count > 0 {
                notify.send(volume[index].parent, event, directory: directory, name: volume[index].name)
            }
            if volume[index].aliases != 0 {
                var entries = inodes()
                while let i = entries.next() {
                    guard volume[i].linked == index else { continue }
                    notify.send(volume[i].parent, event, directory: false, name: volume[i].name)
                }
            }
        }

        mutating func removing(_ i: Int, replacing: Bool = false) {
            guard !Self.onDisk(i) else { return }
            let inode = volume[i].linked ?? i
            #if PACKAGES && XFCE
            if volume[inode].opens == 0 && volume[inode].links == 1 { attributes.clear(inode) }
            #endif
            if volume[inode].opens != 0 && Kqueue.deleted(inode) { notify.wake = true }
            guard notify.active != 0 else { return }
            let directory = volume[i].isDirectory
            if !directory { notify.send(inode, Inotify.attrib, directory: false) }
            if volume[inode].links == 1 { notify.send(inode, Inotify.deleteSelf, directory: directory) }
            if !replacing {
                notify.send(volume[i].parent, Inotify.delete, directory: directory, name: volume[i].name)
            }
        }

        #if NETWORK && LOCAL_SOCKETS
        var local = LocalStreams()
        #endif
        #if hasFeature(Embedded)
        var sendVectors = InlineArray<4, SendFile.Vectors>(repeating: SendFile.Vectors())
        #endif
        // At most one live text reference per scheduler process. Threads
        // share the process reference and never reserve another slot.
        var images = ProcessSlots<ExecutableFile?>(repeating: nil)

        func running(_ file: ExecutableFile) -> Bool {
            for i in 0..<images.count where images[i] == file { return true }
            return false
        }

        mutating func pinText(_ file: ExecutableFile) -> Int {
            for slot in 0..<images.count where images[slot] == nil {
                images[slot] = file
                if case .temporary(let i) = file { volume[i].opens += 1 }
                return slot
            }
            preconditionFailure("text references exceed process slots")
        }

        mutating func unpinText(_ slot: Int) {
            if case .temporary(let i) = images[slot] { unpin(i) }
            images[slot] = nil
        }

        var files = OpenFileSlots<File?>(repeating: nil)
        var records = Records()
        var commandLists = Capability.Lists()
        // A process can have independent opened descriptions, each with
        // multiple aliases. Defer close events until the task table is intact.
        var closedJails: UInt64 = 0
        var processes = InlineArray<64, ProcessDescription?>(repeating: nil)
        var closedProcesses: UInt64 = 0
        var killProcesses: UInt64 = 0
        var timers = OpenFileSlots<TimerFD?>(repeating: nil)
        var nextTimerInode: UInt64 = 2560

        mutating func modified(_ index: Int) {
            report(index, Inotify.modify)
            #if !PACKAGES
            if Self.onDisk(index) { return }
            #endif
            if let now = FileTime.now { volume[index].times.touch(now) }
        }

        #if PACKAGES && XFCE
        var names = DataVolume.NameIndex()
        private(set) var firstVacant = DataVolume.firstSlot

        mutating func diskChild(_ parent: Int, _ name: Span<UInt8>) -> Node? {
            guard let i = names.lookup(parent, name, volume.span) else { return nil }
            return volume[i].isDirectory ? .dir(.scratch(i)) : .temporary(i)
        }

        // One 64-word bitset per parent bucket. Each bit covers 32
        // consecutive slots, wrapping every 131072 slots. Collisions and old
        // bits left behind by renames can only trigger extra checks. The
        // inode's parent and live name are authoritative, and scanning in
        // slot order preserves directory offsets for small read buffers.
        private var children = InlineArray<8192, UInt64>(repeating: 0)

        private static func childIndex(_ parent: Int) -> Int {
            Int((UInt32(truncatingIfNeeded: parent) &* 2654435769) >> 25) * 64
        }

        private func nextChild(_ parent: Int, after start: Int) -> Int? {
            let bucket = Self.childIndex(parent)
            let end = disk.active.upperBound
            var cursor = start
            while cursor < end {
                let word = cursor / 2048
                let candidates = children[bucket + (word & 63)] & (UInt64.max << (cursor / 32 % 64))
                if candidates == 0 { cursor = (word + 1) * 2048; continue }
                let first = word * 2048 + candidates.trailingZeroBitCount * 32
                if first >= end { return nil }
                let limit = min(end, first + 32)
                for i in max(first, cursor)..<limit {
                    if volume[i].parent == parent && volume[i].name.count > 0 && !volume[i].mountedRoot {
                        return i
                    }
                }
                cursor = limit
            }
            return nil
        }

        static func visitDisk(_ parent: Int, _ body: (Span<UInt8>, Node) -> Bool) {
            var cursor = DataVolume.firstSlot
            while true {
                // End the borrow before the visitor queries child metadata.
                let entry = access { table -> (TemporaryFile.Name, Node)? in
                    guard let i = table.nextChild(parent, after: cursor) else { return nil }
                    cursor = i + 1
                    let file = table.volume[i]
                    return (file.name, file.isDirectory ? .dir(.scratch(i)) : .temporary(i))
                }
                guard let (name, node) = entry, body(name.bytes.span.extracting(0..<name.count), node)
                else { return }
            }
        }

        // Count each live name, including aliases, when it enters the
        // index. This keeps stat, end-of-directory and rmdir independent
        // of the number of packages. The index is rebuilt on mount.
        private var dataChildren = TemporaryFile.Children()

        func childCounts(_ parent: Int) -> TemporaryFile.Children {
            parent == -4 ? dataChildren : volume[parent].children
        }

        private mutating func countDirectory(_ i: Int, _ delta: Int32) {
            let parent = volume[i].parent
            // Merged base directories take their metadata from the image.
            guard parent == -4 || parent >= 0 else { return }
            var counts = childCounts(parent)
            if volume[i].isDirectory { counts.directories += delta }
            counts.bytes += Int32(Filesystem.recordSize(volume[i].name.count)) * delta
            if parent == -4 { dataChildren = counts }
            else { volume[parent].children = counts }
        }

        mutating func insertName(_ i: Int) {
            names.insert(i, volume.span)
            children[Self.childIndex(volume[i].parent) + (i / 2048 & 63)] |= 1 << (i / 32 % 64)
            countDirectory(i, 1)
            // Leave unnamed but still open or mapped slots to reusable().
            while firstVacant < DataVolume.slots.upperBound && volume[firstVacant].name.count != 0 {
                firstVacant += 1
            }
        }

        mutating func removeName(_ i: Int, freeing: Bool = true) {
            // Replaced and promoted aliases may be in another directory chunk.
            disk.changed(i)
            names.remove(i, volume.span)
            countDirectory(i, -1)
            if freeing { firstVacant = min(firstVacant, i) }
        }

        // The canonical inode owns the payload, handles and open descriptors.
        // When its last direct name disappears, move one surviving name onto
        // the inode. Every on-disk alias then refers to a named regular file.
        mutating func promoteLink(_ inode: Int) {
            guard volume[inode].name.count == 0 && volume[inode].aliases > 0 else { return }
            for j in disk.active where volume[j].linked == inode {
                removeName(j)
                volume[inode].name = volume[j].name
                volume[inode].parent = volume[j].parent
                volume[inode].aliases -= 1
                volume[j] = TemporaryFile()
                insertName(inode)
                return
            }
            preconditionFailure()
        }

        private mutating func reserveTemporary(_ index: Int, _ length: Int) -> UInt64? {
            let promote = !volume[index].largeTemporary
            if promote && index < DataVolume.inlineEnd && length <= Self.volatileCapacity { return nil }
            if length == 0 {
                disk.pool.discardTemporary(index, &volume)
                return nil
            }
            // Inline pages must keep their physical address until unmapped.
            // Once promoted, pool.resize relocates any live views together.
            let old = volume[index].size
            let borrowed = promote && volume[index].pinned(index)
            if promote {
                if borrowed && !UserSpace.canDetachPrivateViews(index) { return 16 }
                volume[index].size = 0
            }
            var result = disk.pool.resize(index, length, &volume, bytes)
            if result == 28 && DataVolume.expanded && disk.mounted && flush() {
                disk.evict(index, &volume)
                result = disk.pool.resize(index, length, &volume, bytes)
            }
            if promote {
                volume[index].size = old
                if result == nil {
                    // A failed allocation must leave private views coherent.
                    // No user task runs between the preflight and this copy.
                    if borrowed { precondition(UserSpace.detachPrivateViews(index)) }
                    let source = payloadOffset(index)
                    volume[index].largeTemporary = true
                    let destination = payloadOffset(index)
                    if old > 0 {
                        bytes.withBytes(source..<(source + old)) { bytes.store($0, at: destination) }
                    }
                }
            }
            return result
        }

        mutating func reserve(_ index: Int, _ length: Int) -> UInt64? {
            if !Self.onDisk(index) { return reserveTemporary(index, length) }
            let result = disk.resize(index, length, &volume, bytes)
            if result == 28 && DataVolume.expanded {
                guard flush() else { return 5 }
                disk.evict(index, &volume)
                return disk.resize(index, length, &volume, bytes)
            }
            return result
        }

        mutating func ensureResident(_ index: Int) -> Bool {
            if volume[index].extent >= 0 { return true }
            // mmap and the ELF loader still borrow a contiguous span.
            guard volume[index].size <= DataVolume.capacity else { return false }
            if disk.staged == index && !flush() { return false }
            return reserve(index, volume[index].size) == nil
        }

        func direct(_ index: Int, _ length: Int) -> Bool {
            guard Self.onDisk(index), DataVolume.expanded else { return false }
            if disk.staged == index { return true }
            guard max(length, volume[index].size) > DataVolume.streamThreshold else { return false }
            // Keep writes through an existing mapped extent coherent.
            return length > DataVolume.capacity || !volume[index].pinned(index)
        }

        mutating func stream(_ index: Int, size: Int, at offset: Int, _ data: Span<UInt8>) -> UInt64? {
            if let current = disk.staged, current != index, !flush() { return 5 }
            if let error = disk.stream(index, size: size, at: offset, input: data, &volume, bytes) {
                if error == 5 { failed = true }
                return error
            }
            modified(index)
            return nil
        }

        mutating func invalidate(_ index: Int, _ bytes: Range<Int>) {
            if Self.onDisk(index) { disk.pool.invalidate(volume[index].extent, bytes) }
        }
        #endif

        #if PACKAGES
        // Keep active quota files resident. Compaction can move them, so
        // recompute each payload address at the point of access. Offsets
        // refer to file contents and never outlive the table borrow.
        private static var quotaCapacity: Int {
            #if XFCE
            DataVolume.streamThreshold
            #else
            DataVolume.slotBytes
            #endif
        }

        func quotaRecord(_ file: DataQuota, id: UInt64) -> DataQuota.Change {
            let offset = file.offset(id)
            var record = DataQuota.Record()
            if offset + file.size <= volume[file.index].size {
                let start = payloadOffset(file.index) + offset
                record = bytes.withBytes(start..<(start + file.size)) {
                    DataQuota.Record($0, network: file.size == 64)
                }
            }
            if id != 0 {
                for n in 0..<2 where record.fields[n + 6] == 0 {
                    record.fields[n + 6] = file.deadline(n)
                }
            }
            return DataQuota.Change(offset: offset, record: record)
        }

        mutating func activateQuota(_ index: Int, type: Int) -> ResultCode {
            guard !failed else { return .error(30) }
            guard volume[index].attributes.uid == 0, volume[index].attributes.mode & 0o022 == 0
                else { return .error(13) }
            guard disk.quotas[1 - type]?.index != index, !volume[index].pinned(index) else { return .error(16) }
            let length = volume[index].size
            guard length <= Self.quotaCapacity else { return .error(27) }
            #if XFCE
            if DataVolume.accountParent(volume[index].parent) { return .error(30) }
            if !ensureResident(index) { return .error(5) }
            #endif
            let start = payloadOffset(index)
            let wide = length >= 64 && bytes.withBytes(start..<(start + 64)) { DataQuota.wide($0) }
            var file = DataQuota(index: index, size: wide ? 64 : 32)
            guard length % file.size == 0 else { return .error(22) }
            let zero = quotaRecord(file, id: 0).record
            if Int64(bitPattern: zero.fields[6]) > 0 { file.blockGrace = zero.fields[6] }
            if Int64(bitPattern: zero.fields[7]) > 0 { file.inodeGrace = zero.fields[7] }
            disk.quotas[type] = file
            return .value(0)
        }

        mutating func quotaSpace(_ file: DataQuota, _ change: DataQuota.Change) -> UInt64? {
            let end = change.offset + file.size
            if end <= volume[file.index].size { return nil }
            guard end <= Self.quotaCapacity else { return 27 }
            #if XFCE
            if let error = reserve(file.index, end) { return error }
            #endif
            setSize(file.index, end)
            return nil
        }

        mutating func publish(_ file: DataQuota, _ change: DataQuota.Change) {
            let i = file.index
            let start = payloadOffset(i) + change.offset
            var raw = InlineArray<64, UInt8>(repeating: 0)
            var slice = raw.mutableSpan
            change.record.encode(&slice, network: file.size == 64, size: file.size)
            changed(i, payload: true)
            #if XFCE
            invalidate(i, change.offset..<(change.offset + file.size))
            bytes.store(slice.span.extracting(0..<file.size), at: start)
            #else
            for j in 0..<file.size { bytes[start + j] = slice[j] }
            #endif
            modified(i)
        }

        mutating func prepare(_ changes: inout DataQuota.Changes, owner: FilePermissions,
                              blocks: Int, inodes: Int, uid: UInt64, excluding: FilePermissions? = nil) -> UInt64? {
            guard disk.accounting && (blocks != 0 || inodes != 0) else { return nil }
            if blocks > 0 || inodes > 0 { releaseMappedQuotas() }
            for type in 0..<2 {
                guard let file = disk.quotas[type] else { continue }
                let id = type == 0 ? owner.uid : owner.gid
                if id == (type == 0 ? excluding?.uid : excluding?.gid) { continue }
                var change = quotaRecord(file, id: id)
                if (blocks <= 0 && inodes <= 0) && change.offset >= volume[file.index].size { continue }
                guard change.record.adjust(blocks: blocks, inodes: inodes, privileged: uid == 0, file: file)
                    else { return 69 } // EDQUOT
                changes[type] = change
            }
            for type in 0..<2 {
                if let file = disk.quotas[type], let change = changes[type],
                   let error = quotaSpace(file, change) { return error }
            }
            return nil
        }

        mutating func publish(_ changes: DataQuota.Changes) {
            for type in 0..<2 {
                if let file = disk.quotas[type], let change = changes[type] { publish(file, change) }
            }
        }

        mutating func quotaResize(_ index: Int, _ size: Int, uid: UInt64,
                                  _ changes: inout DataQuota.Changes) -> UInt64? {
            guard disk.accounting && Self.onDisk(index) else { return nil }
            if disk.quotaFile(index) { return 16 }
            let delta = DataQuota.blocks(size) - DataQuota.blocks(volume[index].size)
            return prepare(&changes, owner: volume[index].attributes, blocks: delta, inodes: 0, uid: uid)
        }

        // Last-close can precede final munmap. Pin the orphan so allocation
        // cannot recycle its slot before settling its quota. Reap this list
        // on demand without scanning the directory or calling VFS from VM.
        private var mappedQuota: Int32 = -1

        mutating func retire(_ index: Int) {
            guard disk.accounting && Self.onDisk(index) else { return }
            if volume[index].pinned(index) {
                volume[index].opens += 1
                volume[index].quotaNext = mappedQuota
                mappedQuota = Int32(index)
            } else { refund(index) }
        }

        var retainedQuota: Bool { mappedQuota >= 0 }

        mutating func releaseMappedQuotas() {
            var cursor = mappedQuota
            mappedQuota = -1
            while cursor >= 0 {
                let i = Int(cursor)
                cursor = volume[i].quotaNext
                if !volume[i].pinned(i) {
                    volume[i].opens -= 1
                    volume[i].quotaNext = -1
                    refund(i)
                } else {
                    volume[i].quotaNext = mappedQuota
                    mappedQuota = Int32(i)
                }
            }
        }

        // A secondary name never consumes a second inode. Return the
        // original charge only when the last name and description are gone.
        mutating func refund(_ index: Int, excluding: FilePermissions? = nil) {
            guard disk.accounting && Self.onDisk(index) else { return }
            var changes = DataQuota.Changes(repeating: nil)
            // Refunds can only decrease existing records and cannot allocate.
            _ = prepare(&changes, owner: volume[index].attributes,
                        blocks: -DataQuota.blocks(volume[index].size), inodes: -1, uid: 0, excluding: excluding)
            publish(changes)
        }
        #endif

        mutating func discardTemporary(_ index: Int) {
            #if PACKAGES && XFCE
            temporaryEnd = max(temporaryEnd, index + 1)
            disk.pool.discardTemporary(index, &volume)
            #endif
        }

        mutating func unpin(_ index: Int) {
            volume[index].opens -= 1
            #if NATIVE_DISK && !STORAGE
            releaseUnused(index)
            #endif
            #if PACKAGES
            if volume[index].opens == 0 && volume[index].links == 0 {
                #if XFCE
                if !Self.onDisk(index) {
                    attributes.clear(index)
                    trimTemporary()
                }
                #endif
                retire(index)
            }
            #endif
        }

        private mutating func setSize(_ index: Int, _ length: Int) {
            // Zero holes, including stale bytes after truncate or slot reuse.
            let start = payloadOffset(index)
            let old = volume[index].size
            changed(index, payload: true)
            if length > old {
                #if PACKAGES && XFCE
                invalidate(index, old..<length)
                bytes.clear((start + old)..<(start + length))
                #elseif NATIVE_DISK && !STORAGE
                if old < Self.volatileCapacity {
                    for i in old..<min(length, Self.volatileCapacity) { bytes[start + i] = 0 }
                }
                #else
                for i in old..<length { bytes[start + i] = 0 }
                #endif
            }
            volume[index].size = length
            modified(index)
        }

        static func resize(_ index: Int, _ length: UInt64, uid: UInt64 = 0) -> ResultCode {
            guard length <= Int.max else { return .error(22) }
            switch withVolume({ $0[index].special }) {
            case .fifo: return .error(22)
            case .device: return .value(0) // truncate succeeds without allocating storage
            case .none: break
            }
            guard length <= capacity(index) else { return .error(27) }
            #if PACKAGES
            if onDisk(index) && Filesystem.dataFailed { return .error(5) }
            #endif
            return access { table in
                #if PACKAGES
                if length < table.volume[index].size && table.volume[index].pinned(index) {
                    guard table.volume[index].backing(index) == index,
                          UserSpace.detachPrivateViews(index) else { return .error(16) }
                }
                var changes = DataQuota.Changes(repeating: nil)
                if let e = table.quotaResize(index, Int(length), uid: uid, &changes) { return .error(e) }
                #endif
                #if PACKAGES && XFCE
                if length > 0 && table.direct(index, Int(length)) {
                    if let e = table.stream(index, size: Int(length), at: Int(length), Span()) { return .error(e) }
                    if table.disk.accounting { table.publish(changes) }
                    return .value(0)
                }
                if let e = table.reserve(index, Int(length)) { return .error(e) }
                #endif
                #if NATIVE_DISK && !STORAGE
                #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                if let result = table.updateFAT(index, size: Int(length), input: Span(), offset: 0) { return result }
                #endif
                if !table.resizeTail(index, to: Int(length)) { return .error(28) }
                #endif
                table.setSize(index, Int(length))
                #if PACKAGES
                if table.disk.accounting { table.publish(changes) }
                #endif
                return .value(0)
            }
        }

        static func write(_ index: Int, _ input: Span<UInt8>, at offset: Int, uid: UInt64 = 0) -> ResultCode {
            // The caller already capped the copyin at the slot boundary.
            let limit = capacity(index)
            guard offset <= limit, input.count <= limit - offset else { return .error(27) }
            return access { table in
                #if PACKAGES
                if onDisk(index) && table.failed { return .error(5) }
                let length = max(table.volume[index].size, offset + input.count)
                var changes = DataQuota.Changes(repeating: nil)
                if let e = table.quotaResize(index, length, uid: uid, &changes) { return .error(e) }
                #endif
                #if PACKAGES && XFCE
                if table.direct(index, length) {
                    if let e = table.stream(index, size: length, at: offset, input) { return .error(e) }
                    if table.disk.accounting { table.publish(changes) }
                    return .value(UInt64(input.count))
                }
                if let e = table.reserve(index, length) { return .error(e) }
                #endif
                #if NATIVE_DISK && !STORAGE
                #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                if let result = table.updateFAT(index, size: max(table.volume[index].size, offset + input.count),
                                                input: input, offset: offset) { return result }
                #endif
                if offset + input.count > table.volume[index].size &&
                    !table.resizeTail(index, to: offset + input.count) { return .error(28) }
                #endif
                if offset > table.volume[index].size { table.setSize(index, offset) }
                table.changed(index, payload: true)
                #if NATIVE_DISK && !STORAGE
                table.storeTemporary(index, input, at: offset)
                #else
                let start = table.payloadOffset(index) + offset
                #if PACKAGES && XFCE
                table.invalidate(index, offset..<(offset + input.count))
                table.bytes.store(input, at: start)
                #elseif hasFeature(Embedded) && !STORAGE
                table.bytes.store(input, at: start)
                #else
                for i in 0..<input.count { table.bytes[start + i] = input[i] }
                #endif
                #endif
                table.volume[index].size = max(table.volume[index].size, offset + input.count)
                if !input.isEmpty { table.modified(index) }
                #if PACKAGES
                if table.disk.accounting { table.publish(changes) }
                #endif
                return .value(UInt64(input.count))
            }
        }

        #if hasFeature(Embedded)
        private nonisolated(unsafe) static var shared = Table()
        #else
        private static var shared = Table()
        #endif

        // One CPU runs each filesystem operation to completion. Interrupt
        // handlers never touch this storage. Do not yield, switch processes
        // or reenter access while the table is borrowed. Embedded Swift has
        // no global actors, so isolate the one shared borrow here.
        static func access<T>(_ body: (inout Table) -> T) -> T {
            #if hasFeature(Embedded)
            #if PACKAGES && XFCE
            if unsafe shared.volume.count == 0 { unsafe shared.volume.initialize() }
            #endif
            return unsafe body(&shared)
            #else
            body(&shared)
            #endif
        }

        // FreeBSD 15.2 ships empty directories under /var/run and /var/tmp.
        // Seed each root once, preserving the directories' modes and owners.
        static func seed(_ directory: Int, at root: Directory) {
            guard let parent = root.temporaryParent else { return }
            access { table in
                switch root {
                case .log:
                    if table.logMounted { return }
                    table.logMounted = true
                case .run:
                    if table.runtimeMounted { return }
                    table.runtimeMounted = true
                case .varTmp:
                    if table.varTmpMounted { return }
                    table.varTmpMounted = true
                default: return
                }
                BaseImage.visit(directory) { name, child in
                    guard let info = BaseImage.stat(child), info.mode & 0o170000 == 0o040000 else { return true }
                    var entries = table.inodes(creating: true)
                    while let i = entries.next() {
                        guard table.volume[i].reusable(i) else { continue }
                        table.discardTemporary(i)
                        table.volume[i] = TemporaryFile()
                        table.attributes.clear(i)
                        table.volume[i].name = TemporaryFile.Name(name)
                        table.volume[i].parent = parent
                        table.volume[i].isDirectory = true
                        table.volume[i].attributes = FilePermissions(uid: info.uid, gid: info.gid, mode: info.mode & 0o1777)
                        let time = FileTime(seconds: info.mtime)
                        table.volume[i].times = FileTimes(access: time, modified: time, changed: time, birth: time)
                        table.volume[i].size = 0
                        return true
                    }
                    return false
                }
            }
        }

        static func withVolume<T>(_ body: (inout Volume) -> T) -> T {
            access { body(&$0.volume) }
        }

        // A bounded scan avoids a second allocation or reference count.
        // The last close drops the lock along with its owning File.
        func conflicts(_ requested: AdvisoryLock, except slot: Int) -> Bool {
            for i in 0..<files.count where i != slot {
                if let held = files[i]?.lock, held.inode == requested.inode,
                   held.mount == requested.mount, held.exclusive || requested.exclusive {
                    return true
                }
            }
            return false
        }

        static func file(_ slot: Int) -> File? { access { $0.files[slot] } }

        static func available(after index: Int = -1) -> Int? {
            access { table in
                for i in (index + 1)..<table.files.count where table.files[i] == nil { return i }
                return nil
            }
        }

        static func retain(_ slot: Int) {
            access { $0.files[slot]?.references += 1 }
        }

        #if NETWORK && LOCAL_SOCKETS
        // A queued right owns both its file slot and its Capsicum ioctl
        // list. Delivery moves these references to the new descriptor.
        static func retainRight(_ slot: Int, _ grant: Capability) {
            access { table in
                table.commandLists.retain(grant)
                table.files[slot]?.references += 1
            }
        }

        static func discardRight(_ slot: Int, _ grant: Capability) {
            access { $0.commandLists.release(grant) }
            release(slot)
        }

        // A stream waiting in another socket's receive queue can own
        // queued rights of its own. Close the chain iteratively. Each
        // socket can lose its last file reference only once, so one
        // work slot per stream suffices even for duplicate rights.
        static func discardControls(_ index: Int) {
            var pending = LocalStreams.Slots<(Int, Int)>(repeating: (0, 0))
            var count = 0
            var stream = index
            var closing: Int?
            while true {
                while let rights = access({ $0.local.discard(stream) }) {
                    for i in 0..<rights.count {
                        let slot = rights[i], grant = rights.grant(i)
                        access { $0.commandLists.release(grant) }
                        if let file = file(slot), file.references == 1,
                           case .local(let child, _, _) = file.node {
                            pending[count] = (slot, child)
                            count += 1
                        } else {
                            releaseDrained(slot)
                        }
                    }
                }
                if let closing { releaseDrained(closing) }
                guard count > 0 else { return }
                count -= 1
                (closing, stream) = pending[count]
            }
        }
        #endif

        static func release(_ slot: Int) {
            #if NETWORK && LOCAL_SOCKETS
            if let file = file(slot), file.references == 1, case .local(let i, _, _) = file.node {
                discardControls(i)
            }
            #endif
            releaseDrained(slot)
        }

        #if NATIVE_DISK && !XFCE
        func hasOtherDescription(_ node: Node, excluding slot: Int = -1) -> Bool {
            for index in 0..<files.count where index != slot && files[index]?.node == node { return true }
            return false
        }
        #endif

        private static func releaseDrained(_ slot: Int) {
            access { table in
                guard let file = table.files[slot] else { return }
                if file.references > 1 {
                    table.files[slot]?.references -= 1
                    return
                }
                #if NATIVE_DISK && !XFCE
                if case .base(let i) = file.node, NativeFiles.retired(i),
                   !table.hasOtherDescription(file.node, excluding: slot) {
                    NativeFiles.closeRetired(i)
                }
                #endif
                // O_PATH pins the inode without opening a device, FIFO or
                // ordinary file. Never invoke a device close or emit IN_CLOSE.
                if file.pathOnly {
                    if let i = file.node.temporaryIndex { table.unpin(i) }
                    table.files[slot] = nil
                    return
                }
                if let i = file.node.watchIndex {
                    table.report(i, file.flags & 3 == 0 ? Inotify.closeRead : Inotify.closeWrite)
                }
                // A channel endpoint and a temporary inode each take one
                // reference per open description, independent of aliases.
                switch file.node {
                #if NETWORK
                case .inet(let i, _, _): Network.release(i)
                #if INTERFACES
                case .control(let i, _, _): Interfaces.close(i)
                #endif
                #endif
                #if GRAPHICS && FRAMEBUFFER
                case .video: Framebuffer.vtClose(slot)
                case .mouse: Framebuffer.mouseClose(slot)
                #if arch(arm64) && XFCE && !GOP
                case .drm: KMS.close(slot)
                case .devctl: DisplayEvents.close(slot)
                #endif
                #endif
                #if NETWORK && LOCAL_SOCKETS
                case .local(let i, _, _):
                    if let inode = table.local.close(i) { table.volume[inode].opens -= 1 }
                #endif
                case .pty(let i, let master): Pseudoterminal.withPair(i) { $0.close(master: master) }
                case .shm(let i): PosixSHM.access { $0.close(i) }
                case .mq(let i): PosixMQ.access { $0.close(i) }
                case .jail(let ticket, _):
                    if ticket != 0 && file.jailOwner { table.closedJails |= 1 << ((ticket >> 20) & 7) }
                case .process(let i):
                    // Each independent open has its own kill-on-close
                    // policy. Only the last one releases the PID pin.
                    if !file.processDaemon { table.killProcesses |= 1 << i }
                    table.processes[i]?.opens -= 1
                    if table.processes[i]?.opens == 0 {
                        table.closedProcesses |= 1 << i
                        table.processes[i] = nil
                    }
                case .kqueue(let i): Kqueue.release(i)
                case .ksem(let i): table.semaphores.close(i)
                case .timer(let i): table.timers[i] = nil
                case .notify(let i, _, _): table.notify.close(i)
                case .channel(let i, _, _): Pipes.release(i)
                case .temporary(let i), .dir(.scratch(let i)):
                    if let fifo = file.fifo {
                        if fifo.close() { table.volume[i].special = .fifo(nil, owner: 0) }
                        table.notify.wake = true
                    }
                    table.unpin(i)
                default: break
                }
                table.files[slot] = nil
            }
        }
    }

    // Bound to the open descriptor, never to the inode or open description.
    private(set) var capabilityMode = false
    private(set) var hasLimits = false

    func capability(_ raw: UInt64) -> Capability? {
        let i = Int(UInt32(truncatingIfNeeded: raw))
        guard i < descriptors.count else { return nil }
        return descriptors[i]?.capability
    }

    // A future worker may use these scalar fields without borrowing Table.
    // The snapshot itself does not authorize I/O: the boot CPU must recheck
    // the descriptor immediately before submitting a worker round.
    struct WorkerDescriptionSnapshot {
        let fd: Int
        let slot: Int
        let identity: UInt64
        let flags: UInt32
        let writable: Bool
        let canWrite: Bool
        let canPwrite: Bool
        // Before this scope took its temporary reference, no other fd,
        // process or queued right shared the open description's offset.
        let soleOwnerAtPin: Bool
        let nativeIndex: Int?
        let nativeIncarnation: UInt64
    }

    // Called only on the boot CPU. The scoped reference holds the open
    // description across close/dup/fd reuse, including while workers run.
    // It does not pin user pages or grant parallel access to Table or UFS.
    mutating func withWorkerDescription<T>(_ rawFD: UInt64,
                                           _ body: (inout Filesystem, WorkerDescriptionSnapshot) -> T) -> T? {
        guard fileGroup == 0, rawFD < UInt64(descriptors.count),
              let handle = descriptors[Int(rawFD)] else { return nil }
        let snapshot: WorkerDescriptionSnapshot? = Table.access { table in
            guard let file = table.files[handle.slot] else { return nil }
            table.files[handle.slot]?.references += 1
            #if NATIVE_DISK
            let nativeIndex: Int?
            if case .base(let index) = file.node { nativeIndex = index }
            else { nativeIndex = nil }
            let nativeIncarnation = file.nativeIncarnation
            #else
            let nativeIndex: Int? = nil
            let nativeIncarnation: UInt64 = 0
            #endif
            return WorkerDescriptionSnapshot(
                fd: Int(rawFD), slot: handle.slot, identity: file.descriptionID,
                flags: file.flags, writable: !file.pathOnly && file.flags & 3 != 0,
                canWrite: !file.pathOnly && file.flags & 3 != 0 && handle.capability.allows(2),
                canPwrite: !file.pathOnly && file.flags & 3 != 0 && handle.capability.allows(14),
                soleOwnerAtPin: file.references == 1,
                nativeIndex: nativeIndex, nativeIncarnation: nativeIncarnation
            )
        }
        guard let snapshot else { return nil }
        defer { Table.release(snapshot.slot) }
        return body(&self, snapshot)
    }

    // Only the boot CPU calls this while it owns the filesystem round.
    // A reduced per-fd right, closed/reused fd, or replaced description
    // invalidates a pending worker operation even if its old slot is pinned.
    // Implicit-offset I/O additionally requires one owner before pin and
    // only that owner plus this scope's pin at submission. Positioned I/O
    // still needs separate range and filesystem transaction ownership.
    func workerDescriptionMatches(_ snapshot: WorkerDescriptionSnapshot,
                                  positionedWrite: Bool) -> Bool {
        guard fileGroup == 0, snapshot.fd < descriptors.count,
              let handle = descriptors[snapshot.fd], handle.slot == snapshot.slot,
              snapshot.writable,
              handle.capability.allows(positionedWrite ? 14 : 2),
              positionedWrite ? snapshot.canPwrite : snapshot.canWrite,
              let file = Table.file(snapshot.slot), file.descriptionID == snapshot.identity,
              file.flags == snapshot.flags,
              positionedWrite || (snapshot.soleOwnerAtPin && file.references == 2)
        else { return false }
        #if NATIVE_DISK
        if file.nativeIncarnation != snapshot.nativeIncarnation { return false }
        switch file.node {
        case .base(let index): return snapshot.nativeIndex == index
        default: return snapshot.nativeIndex == nil
        }
        #else
        return true
        #endif
    }

    private mutating func inheritCapability(_ parent: Capability, at fd: Int) {
        guard parent.restricted else { return }
        Table.access { $0.commandLists.retain(parent) }
        descriptors[fd]?.capability = parent
    }

    func permittedIoctl(_ rights: Capability, _ command: UInt64) -> Bool {
        Table.access { $0.commandLists.permits(rights, command: command) }
    }

    mutating func capabilityCall(_ r: UserFrame) -> ResultCode {
        if r.x8 == 516 {
            capabilityMode = true
            return .value(0)
        }
        if r.x8 == 517 {
            return UserSpace.write(r.x0, 4) { $0.put(0, capabilityMode ? 1 : 0, width: 4) } ? .value(0) : .error(14)
        }
        let raw = r.x8 == 515 ? r.x1 : r.x0
        let original = capability(raw)
        var rights = original ?? Capability()
        let result = Table.access { $0.commandLists.call(r, valid: original != nil, rights: &rights) }
        if case .value = result, r.x8 == 533 || r.x8 == 534 || r.x8 == 536 {
            descriptors[Int(UInt32(truncatingIfNeeded: raw))]?.capability = rights
            if rights.restricted { hasLimits = true }
        }
        return result
    }

    var groups = GroupSet(0)
    var descriptorLimit = DescriptorCapacity.perProcess
    var fileGroup: UInt64 = 0 // RFPROC peer slots including self, zero for private

    // Encode in exclusive dispatch. Fast calls use only private copies and check
    // the ticket again at the trap before using a mutable snapshot.
    struct WorkerFstat {
        let fd: Int
        let bytes: InlineArray<224, UInt8>
    }

    func workerFstat(_ rawFD: UInt64) -> WorkerFstat? {
        guard fileGroup == 0, rawFD < UInt64(descriptors.count),
              let handle = descriptors[Int(rawFD)], handle.capability.allows(0x80000),
              let file = Table.file(handle.slot),
              case .base = file.node, file.node.mode & 0o170000 == 0o100000
        else { return nil }
        #if MAC_BIBA
        guard file.node.mount == 5 || file.node.biba.dominates(groups.biba.effective) else { return nil }
        #endif
        #if NATIVE_DISK
        // Native writes can update size and timestamps without advancing
        // the directory writer generation. Resolve these under an inode claim.
        if case .base(let i) = file.node, NativeFiles.owns(i) { return nil }
        #endif
        var bytes = InlineArray<224, UInt8>(repeating: 0)
        var span = bytes.mutableSpan
        file.node.statFields().encode(into: &span)
        return WorkerFstat(fd: Int(rawFD), bytes: bytes)
    }

    // This boot-image path excludes native disks, including base-image
    // entries that an installed root has replaced with mutable contents.
    func workerImmutablePread(_ rawFD: UInt64) -> BaseImage.WorkerPayload? {
        #if FULL_BASE && !NATIVE_DISK
        guard !capabilityMode, !hasLimits, rawFD < UInt64(descriptors.count),
              let handle = descriptors[Int(rawFD)],
              let file = Table.file(handle.slot), file.readable, !file.stream,
              case .base(let index) = file.node
        else { return nil }
        return BaseImage.workerPayload(index)
        #else
        return nil
        #endif
    }

    // A positioned read does not change the open description. Sequential
    // read needs one owner for the offset: dup and fork can share a File even
    // when their descriptor tables are private, so require one reference.
    struct WorkerImmutableRead {
        let fd: Int
        let slot: Int
        let identity: UInt64
        let flags: UInt32
        let index: Int
        let offset: Int
        let payload: BaseImage.WorkerPayload
    }

    func workerImmutableRead(_ rawFD: UInt64) -> WorkerImmutableRead? {
        #if FULL_BASE && !NATIVE_DISK
        guard fileGroup == 0, !capabilityMode, !hasLimits,
              rawFD < UInt64(descriptors.count),
              let handle = descriptors[Int(rawFD)], handle.capability.allows(1),
              let file = Table.file(handle.slot), file.references == 1,
              file.readable, !file.stream,
              case .base(let index) = file.node,
              let payload = BaseImage.workerPayload(index)
        else { return nil }
        return WorkerImmutableRead(fd: Int(rawFD), slot: handle.slot,
                                   identity: file.descriptionID, flags: file.flags,
                                   index: index,
                                   offset: file.offset, payload: payload)
        #else
        return nil
        #endif
    }

    // Commit in exclusive dispatch. Single-thread ownership and the sole reference
    // protect the offset even while other processes execute.
    func commitWorkerImmutableRead(_ snapshot: WorkerImmutableRead, to end: Int) {
        #if FULL_BASE && !NATIVE_DISK
        precondition(end >= snapshot.offset && end <= max(snapshot.offset, snapshot.payload.count))
        precondition(snapshot.fd < descriptors.count &&
                     descriptors[snapshot.fd]?.slot == snapshot.slot &&
                     descriptors[snapshot.fd]?.capability.allows(1) == true)
        let committed = Table.access { table in
            guard let file = table.files[snapshot.slot], file.references == 1,
                  file.descriptionID == snapshot.identity,
                  file.flags == snapshot.flags,
                  file.offset == snapshot.offset, file.readable,
                  case .base(let index) = file.node, index == snapshot.index
            else { return false }
            table.files[snapshot.slot]?.offset = end
            return true
        }
        precondition(committed)
        #endif
    }

    #if NATIVE_DISK && hasFeature(Embedded)
    struct WorkerNativePread {
        let epoch: UInt64
        var length: Int
        var bytes: InlineArray<256, UInt8>
    }

    // A sequential read additionally owns the open description's offset.
    // The payload is the same private copy used by native pread; workers
    // never inspect the UFS vnode, registry or descriptor table.
    struct WorkerNativeRead {
        let fd: Int
        let slot: Int
        let identity: UInt64
        let flags: UInt32
        let index: Int
        let incarnation: UInt64
        let offset: Int
        let length: Int
    }

    func workerNativeRead(_ rawFD: UInt64) -> (WorkerNativeRead, WorkerNativePread)? {
        guard fileGroup == 0, !capabilityMode, !hasLimits,
              rawFD < UInt64(descriptors.count),
              let handle = descriptors[Int(rawFD)], handle.capability.allows(1),
              let file = Table.file(handle.slot), file.references == 1,
              file.readable, !file.stream, file.offset >= 0,
              case .base(let index) = file.node, NativeFiles.owns(index),
              let info = NativeFiles.stat(index),
              info.mode & 0o170000 == 0o100000, info.size <= 256,
              file.nativeIncarnation != 0,
              file.nativeIncarnation == NativeFiles.incarnation(index),
              let payload = workerNativePread(rawFD), payload.length == Int(info.size)
        else { return nil }
        return (WorkerNativeRead(fd: Int(rawFD), slot: handle.slot,
                                 identity: file.descriptionID, flags: file.flags,
                                 index: index, incarnation: file.nativeIncarnation,
                                 offset: file.offset,
                                 length: payload.length), payload)
    }

    // File size may already have changed since the final successful read.
    // Only the exclusive description and its offset must still be ours.
    func commitWorkerNativeRead(_ snapshot: WorkerNativeRead, to end: Int) {
        precondition(end >= snapshot.offset && end <= max(snapshot.offset, snapshot.length))
        precondition(snapshot.fd < descriptors.count &&
                     descriptors[snapshot.fd]?.slot == snapshot.slot &&
                     descriptors[snapshot.fd]?.capability.allows(1) == true)
        let committed = Table.access { table in
            guard let file = table.files[snapshot.slot], file.references == 1,
                  file.descriptionID == snapshot.identity,
                  file.flags == snapshot.flags,
                  file.nativeIncarnation == snapshot.incarnation,
                  file.offset == snapshot.offset, file.readable,
                  case .base(let index) = file.node, index == snapshot.index
            else { return false }
            table.files[snapshot.slot]?.offset = end
            return true
        }
        precondition(committed)
    }

    // Only UFS has passed the installed-disk and cold-import gates for this
    // fast path. A native vnode is mutable, so never expose its cache or
    // filesystem state to a worker. The single thread owns its descriptor
    // table. The disk epoch orders each copy before conflicting writes.
    // Live mappings are excluded because stores bypass that ordering.
    func workerNativePread(_ rawFD: UInt64) -> WorkerNativePread? {
        guard fileGroup == 0, !NativeFiles.zfs, !capabilityMode, !hasLimits,
              rawFD < UInt64(descriptors.count),
              let handle = descriptors[Int(rawFD)],
              let file = Table.file(handle.slot), file.readable, !file.stream,
              case .base(let index) = file.node, NativeFiles.owns(index),
              let info = NativeFiles.stat(index),
              info.mode & 0o170000 == 0o100000, info.size <= 256,
              file.nativeIncarnation != 0,
              file.nativeIncarnation == NativeFiles.incarnation(index),
              !PosixSHM.access({ $0.hasNative(info.inode) })
        else { return nil }
        #if !XFCE
        // Account replacement can preserve an unlinked old version in a
        // private slot. Use ordinary dispatch for its read and close lifecycle.
        if NativeFiles.retired(index) { return nil }
        #endif
        var bytes = InlineArray<256, UInt8>(repeating: 0)
        let length = Int(info.size)
        if length > 0 {
            var part = bytes.mutableSpan._consumingExtracting(0..<length)
            guard NativeFiles.read(index, offset: 0, into: &part) == length else { return nil }
        }
        return WorkerNativePread(epoch: NativeFiles.snapshotEpoch.current, length: length, bytes: bytes)
    }
    #endif

    // FreeBSD vn_rlimit_fsizex clips a crossing write. Only a nonempty
    // write starting at or beyond the process limit generates SIGXFSZ.
    // Keep the signal distinct from EFBIG due to filesystem capacity.
    struct FileSizeLimit {
        var bytes = UInt64(Int64.max)
        private var exceeded = false

        mutating func permits(_ size: UInt64) -> Bool {
            if size <= bytes { return true }
            exceeded = true
            return false
        }

        mutating func takeSignal() -> Bool {
            defer { exceeded = false }
            return exceeded
        }
    }
    var fileSize = FileSizeLimit()

    private var descriptors = DescriptorSlots<Descriptor?>(repeating: nil)
    private var mask: UInt64 = 0o022
    var creationMask: UInt64 { mask }
    private var cwd: Directory = .root
    // FreeBSD pwd_rdir and pwd_jdir. The first chroot also establishes
    // a persistent upper boundary for ".." after subsequent root changes.
    private var root: Directory = .root
    private var firstRoot: Directory?
    // Per-thread hold on an open description during rendezvous or blocked I/O.
    var waitingFIFO: Int?
    private var line = SerialLine()
    private var serialGeneration: UInt64 = 0

    init() { self.init(console: true) }

    private init(console: Bool) {
        guard console else { return }
        for fd in 0...2 {
            guard let slot = Table.available() else { break }
            install(.console, flags: fd == 0 ? 0 : 1, at: fd, slot: slot)
        }
    }

    // The caller checks descriptor and description capacity before any
    // operation that can create or truncate a file.
    private mutating func install(_ node: Node, flags: UInt32, at fd: Int, slot: Int,
                                  lock: AdvisoryLock? = nil, chargeUID: UInt64 = 0, pathEvents: Bool = false) {
        Table.access { table in
            if let i = node.temporaryIndex {
                table.volume[i].opens += 1
            }
            if node == .console && flags & Self.pathFlag == 0 && serialGeneration != table.serialGeneration {
                // Discard old line input and terminal control, preserving
                // the process session for a fresh TIOCSCTTY.
                let session = line.session
                line = SerialLine()
                line.session = session
                serialGeneration = table.serialGeneration
            }
            let status = (flags & (Self.pathFlag | Self.syncFlags | 0x4000f)) | (pathEvents ? 0x0080_0000 : 0)
            var opened = File(node: node, flags: status, descriptionID: table.freshDescriptionID(),
                              chargeUID: UInt32(truncatingIfNeeded: chargeUID), lock: lock)
            #if NATIVE_DISK
            if case .base(let i) = node { opened.nativeIncarnation = NativeFiles.incarnation(i) }
            #endif
            table.files[slot] = opened
        }
        descriptors[fd] = Descriptor(slot: slot, closeOnExec: flags & Self.closeOnExec != 0,
                                     closeOnFork: flags & Self.closeOnFork != 0)
    }

    private var pty: Pseudoterminal.Handle?
    func controls(_ terminal: Pseudoterminal.Handle) -> Bool { pty == terminal }
    var controllingTTY: (device: UInt64, foreground: UInt64)? {
        if let pty {
            guard Pseudoterminal.active(pty),
                  let fg = Pseudoterminal.withPair(pty.index, { $0.foreground }) else { return nil }
            return (Node.pty(pty.index, master: false).inode, fg)
        }
        guard let fg = line.foreground, Table.access({ $0.serialGeneration }) == serialGeneration else { return nil }
        return (Node.console.inode, fg)
    }

    static func resizedConsole() -> (group: UInt64, device: UInt64)? {
        Table.access { table in
            guard let group = table.resizedGroup else { return nil }
            table.resizedGroup = nil
            return (group, Node.console.inode)
        }
    }

    func writeConsole(_ byte: UInt8) { line.output(byte) }

    mutating func newSession(_ id: UInt64) {
        pty = nil
        line.session = id
        line.foreground = nil
    }

    // KCMP_FILE compares open descriptions, KCMP_FILEOBJ compares the
    // underlying kernel objects. Expose only relative order, never pointers.
    func compareFile(_ first: UInt64, with other: borrowing Filesystem,
                     _ second: UInt64, object: Bool) -> ResultCode {
        let a = Int(first & 0xffff_ffff), b = Int(second & 0xffff_ffff)
        guard a < descriptors.count, b < other.descriptors.count,
              let x = descriptors[a]?.slot, let y = other.descriptors[b]?.slot else { return .error(9) }
        if x == y { return .value(0) }
        if !object { return .value(x < y ? 1 : 2) }
        guard let l = node(a), let r = other.node(b) else { return .error(9) }
        if l == r { return .value(0) }
        if l.mount != 5 && r.mount != 5 {
            if l.mount != r.mount { return .value(l.mount < r.mount ? 1 : 2) }
            let left = l.inode, right = r.inode
            return .value(left == right ? 0 : (left < right ? 1 : 2))
        }
        if l.mount != r.mount { return .value(3) } // unlike object types
        switch (l, r) {
        case (.jail(let a, _), .jail(let b, _)):
            return .value(a == b ? 0 : ((a & 0xfffff) < (b & 0xfffff) ? 1 : 2))
        case (.ksem(let a), .ksem(let b)), (.mq(let a), .mq(let b)),
             (.shm(let a), .shm(let b)), (.process(let a), .process(let b)): return .value(a < b ? 1 : 2)
        case (.channel, .channel), (.timer, .timer), (.event, .event),
             (.kqueue, .kqueue), (.notify, .notify): return .value(x < y ? 1 : 2)
        default:
            if l.stream && r.stream { return .error(45) }
            return .value(3)
        }
    }

    #if MAC_BIBA
    // MAC labels belong to the inode, never the descriptor or pathname.
    // Only volatile scratch inodes have writable label backing. Immutable
    // mounts report EOPNOTSUPP as vn_setlabel does without MNT_MULTILABEL.
    func macVnode(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let setting = r.x8 == 388 || r.x8 == 389 || r.x8 == 411
        let request: MACLabel.Request
        switch MACLabel.copyIn(r.x1, setting: setting) {
        case .invalid(let error): return .error(error)
        case .request(let input): request = input
        }
        let entry: Node
        if r.x8 == 386 || r.x8 == 388 {
            guard let target = node(Int(r.x0 & 0xffff_ffff)) else { return .error(9) }
            guard target.mount != 5 else { return .error(22) }
            entry = target
        } else {
            if setting && request.change == nil { return .error(22) }
            switch lookup(r.x0, uid: uid, follow: r.x8 != 410 && r.x8 != 411) {
            case .error(let error): return .error(error)
            case .missing: return .error(2)
            case .found(let target): entry = target
            }
        }
        if !setting { return Biba.output(request, entry.biba) }
        guard let change = request.change else { return .error(22) }
        guard let i = entry.temporaryIndex, entry.mount == 3 else { return .error(45) }
        guard change.range == nil, let level = change.level else { return .error(22) }
        if let error = groups.biba.relabelError(entry.biba, level) { return .error(error) }
        guard uid == 0 || uid == entry.permissions?.uid else { return .error(1) }
        Table.withVolume { $0[i].biba = level }
        return .value(0)
    }
    #endif

    func hasDescriptor(_ fd: UInt64) -> Bool { node(Int(fd & 0xffff_ffff)) != nil }

    func pathOnly(_ fd: Int) -> Bool {
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd] else { return false }
        return Table.file(handle.slot)?.pathOnly == true
    }

    private func node(_ fd: Int) -> Node? {
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd] else { return nil }
        return Table.file(handle.slot)?.node
    }

    var pollTimer: UInt64?
    var pollConsole = false
    var pipeInterests = Pipes.Interests()
    #if hasFeature(Embedded)
    // Transferred to the calling thread before the dispatcher can yield.
    var pendingVectors: UserSpace.PipeVectors?
    #endif
    static var systemOpenFiles: UInt64 {
        Table.access { table in
            var n: UInt64 = 0
            for i in 0..<table.files.count where table.files[i] != nil { n += 1 }
            return n
        }
    }

    // RLIMIT_NOFILE counts descriptors including aliases. The UID limits
    // count allocations, once per open description even across fork and dup.
    var openCount: UInt64 {
        var n: UInt64 = 0
        for i in 0..<descriptors.count where descriptors[i] != nil { n += 1 }
        return n
    }

    static func usage(_ which: UInt32, uid: UInt64) -> UInt64 {
        Table.access { table in
            var n: UInt64 = 0
            if which == 15 {
                var entries = table.inodes()
                while let i = entries.next() {
                    guard case .fifo(let input?, let owner) = table.volume[i].special,
                          owner == uid else { continue }
                    n += Pipes.reserved(input)
                }
            }
            for i in 0..<table.files.count {
                guard let file = table.files[i] else { continue }
                switch file.node {
                case .pty(_, true) where which == 11 && file.chargeUID == uid: n += 1
                case .kqueue where which == 13 && file.chargeUID == uid: n += 1
                case .channel(let index, let owner, _) where which == 15 && owner == uid:
                    n += Pipes.reserved(index)
                default: break
                }
            }
            return n
        }
    }

    private var textSlot: Int?
    private var queueFDs = 0
    private func releaseClaims(_ fd: Int, owner: UInt64? = nil) {
        let lockPID = owner ?? recordOwner, noticePID = owner ?? notifyingPID
        if lockPID != 0, let node = node(fd), let key = AdvisoryLock(node, exclusive: false) {
            Table.access { $0.records.close(key, owner: lockPID) }
        }
        if noticePID != 0, case .mq(let i) = node(fd) {
            PosixMQ.access { $0.deregister(i, pid: noticePID, fd: fd) }
        }
    }

    private mutating func close(_ fd: Int) {
        guard let handle = descriptors[fd] else { return }
        if fileGroup == 0 {
            releaseClaims(fd)
        } else {
            // Closing a shared fd releases locks held through it by any
            // member of the table, including a different process.
            var members = fileGroup
            while members != 0 {
                let pid = UInt64(members.trailingZeroBitCount + 1)
                members &= members - 1
                releaseClaims(fd, owner: pid)
            }
        }
        if queueFDs > 0 {
            if case .kqueue = node(fd) { queueFDs -= 1 }
            for i in 0..<descriptors.count {
                if case .kqueue(let index) = node(i) { Kqueue.detach(index, fd: fd) }
            }
        }
        descriptors[fd] = nil
        if hasLimits { Table.access { $0.commandLists.release(handle.capability) } }
        Table.release(handle.slot)
    }

    // Shared rfork tables own one set of file and directory references.
    // Credentials, text image and blocked calls remain per-process.
    mutating func shareFiles(from other: borrowing Filesystem) {
        fileGroup = other.fileGroup
        descriptors = other.descriptors
        hasLimits = other.hasLimits
        queueFDs = other.queueFDs
        cwd = other.cwd
        root = other.root
        firstRoot = other.firstRoot
        mask = other.mask
    }

    mutating func onFork(empty: Bool = false, sharing: Bool = false) {
        waitingFIFO = nil
        notifyingPID = 0
        recordOwner = 0
        if let slot = textSlot {
            textSlot = Table.access { table in
                let file = table.images[slot]!
                return table.pinText(file)
            }
        }
        if !sharing { copyFiles(empty: empty) }
    }

    // Acquire references when forking a private table or unsharing.
    mutating func copyFiles(empty: Bool = false) {
        fileGroup = 0
        if recordOwner != 0 || notifyingPID != 0 {
            for fd in 0..<descriptors.count where descriptors[fd] != nil { releaseClaims(fd) }
        }
        cwd.pin(1)
        root.pin(1)
        firstRoot?.pin(1)
        if empty {
            // No child references have been acquired. Dropping these
            // copies must not close any descriptor owned by the parent.
            for fd in 0..<descriptors.count { descriptors[fd] = nil }
            queueFDs = 0
            mask = 0o022
            return
        }
        for fd in 0..<descriptors.count {
            guard let handle = descriptors[fd] else { continue }
            if queueFDs > 0, case .kqueue = node(fd) {
                descriptors[fd] = nil
                queueFDs -= 1
            } else if handle.closeOnFork { descriptors[fd] = nil }
            else {
                Table.retain(handle.slot)
                if hasLimits { Table.access { $0.commandLists.retain(handle.capability) } }
            }
        }
    }

    mutating func onExit(sharing: Bool = false) {
        fileGroup = 0
        if let slot = textSlot {
            Table.access { $0.unpinText(slot) }
            textSlot = nil
        }
        if let slot = waitingFIFO { Self.cancelFIFO(slot); waitingFIFO = nil }
        if sharing {
            for fd in 0..<descriptors.count where descriptors[fd] != nil {
                releaseClaims(fd)
                descriptors[fd] = nil
            }
            queueFDs = 0
            cwd = .root
            root = .root
            firstRoot = nil
            return
        }
        setWorkingDirectory(.root)
        root.pin(-1)
        firstRoot?.pin(-1)
        root = .root
        firstRoot = nil
        for fd in 0..<descriptors.count { close(fd) }
    }

    mutating func clearDescriptors() {
        for fd in 0..<descriptors.count { close(fd) }
        mask = 0o022
    }

    mutating func bootText(_ path: Span<UInt8>, uid: UInt64) {
        if case .found(let node) = resolve(path, uid: uid), let file = node.executableFile {
            textSlot = Table.access { $0.pinText(file) }
        }
    }

    // Called only after a successful image load. The loader and this
    // commit run on one CPU without yielding to a competing writer.
    mutating func onExec(_ file: ExecutableFile? = nil) {
        if fileGroup != 0 { copyFiles() }
        let old = textSlot
        textSlot = Table.access { table in
            if let old { table.unpinText(old) }
            guard let file else { return nil }
            return table.pinText(file)
        }
        for i in 0..<descriptors.count where descriptors[i]?.closeOnExec == true { close(i) }
    }

    #if NETWORK
    private static func socketFlags(_ type: UInt64) -> UInt32 {
        var flags: UInt32 = 2
        if type & 0x1000_0000 != 0 { flags |= closeOnExec }
        if type & 0x2000_0000 != 0 { flags |= 4 }
        if type & 0x4000_0000 != 0 { flags |= closeOnFork }
        return flags
    }
    #endif

    private mutating func socketpair(_ r: UserFrame, uid: UInt64, pid: UInt64 = 0) -> ResultCode {
        // FreeBSD 15.2 kern_socketpair strips SOCK_* flags before socreate.
        let family = UInt32(truncatingIfNeeded: r.x0)
        let type = UInt32(truncatingIfNeeded: r.x1)
        let kind = type & ~0x7000_0000
        let proto = UInt32(truncatingIfNeeded: r.x2)
        guard family == 1 || family == 2 || family == 28 else { return .error(47) }
        guard kind != 0 else { return .error(43) }
        // socreate resolves a protocol before checking for a pair
        // operation. Internet protocols have no pru_connect2.
        if family != 1 {
            guard kind == 1 || kind == 2 || kind == 3 else { return .error(proto == 0 ? 41 : 43) }
            if proto != 0 && !(kind == 1 && proto == 6 || kind == 2 && proto == 17 || kind == 3 && proto < 256) {
                return .error(43)
            }
            return .error(45)
        }
        // FreeBSD local protocols are selected by type alone.
        guard kind == 1 || kind == 2 || kind == 5 else { return .error(proto == 0 ? 41 : 43) }
        var flags: UInt32 = 0
        if type & 0x1000_0000 != 0 { flags |= Self.closeOnExec }
        if type & 0x2000_0000 != 0 { flags |= 4 }
        if type & 0x4000_0000 != 0 { flags |= Self.closeOnFork }
        return pair(r.x3, flags: flags, uid: uid, socket: true, seqpacket: kind == 5, datagram: kind == 2, pid: pid)
    }

    private mutating func pair(_ address: UInt64, flags: UInt32, uid: UInt64, socket: Bool,
                               seqpacket: Bool = false, datagram: Bool = false, pid: UInt64 = 0) -> ResultCode {
        guard flags & ~(Self.closeOnExec | Self.closeOnFork | 4) == 0 else { return .error(22) }
        var first: Int?
        var second: Int?
        for fd in 0..<descriptorLimit where descriptors[fd] == nil {
            if first == nil { first = fd } else { second = fd; break }
        }
        guard let first, let second else { return .error(24) }
        guard let left = Table.available(), let right = Table.available(after: left) else { return .error(23) }
        guard let (a, b) = Pipes.allocate(socket: socket, seqpacket: seqpacket, datagram: datagram)
            else { return .error(socket ? 55 : 23) }
        // One open description per endpoint. Unwind both on failed copyout.
        let owner = UInt32(truncatingIfNeeded: uid)
        let group = UInt32(truncatingIfNeeded: groups.effective)
        var firstNode = Node.channel(a, uid: owner, gid: group)
        var secondNode = Node.channel(b, uid: owner, gid: group)
        #if NETWORK && LOCAL_SOCKETS
        if socket && !seqpacket && !datagram {
            let peer = LocalPeer(uid: uid, pid: pid, groups: groups)
            guard let endpoints = Table.access({ $0.local.pair(a, b, peer: peer) }) else {
                Pipes.release(a)
                Pipes.release(b)
                return .error(55)
            }
            firstNode = .local(endpoints.0, uid: owner, gid: group)
            secondNode = .local(endpoints.1, uid: owner, gid: group)
        }
        #endif
        install(firstNode, flags: flags | 2, at: first, slot: left)
        install(secondNode, flags: flags | 2, at: second, slot: right)
        guard UserSpace.write(address, 8, { output in
            output.put(0, UInt64(first), width: 4)
            output.put(4, UInt64(second), width: 4)
        }) else {
            close(first)
            close(second)
            return .error(14)
        }
        return .value(0)
    }

    // FreeBSD 15.2 libc encodes descriptor flags in bits 16...31 of
    // fcntl's int command. The low half identifies F_DUP3FD.
    static func isDup3Command(_ command: UInt64) -> Bool { command & 0xffff == 24 }

    private mutating func duplicate(_ source: Int, _ target: Int, fixed: Bool, cloexec: Bool, clofork: Bool = false) -> ResultCode {
        guard source >= 0, source < descriptors.count, let handle = descriptors[source] else { return .error(9) }
        guard target >= 0 && target < descriptorLimit else { return .error(fixed ? 9 : 22) }
        if fixed && target == source {
            // dup3() rejects this in libc. Direct fcntl adds requested
            // bits to the existing descriptor without closing it.
            if cloexec { descriptors[source]?.closeOnExec = true }
            if clofork { descriptors[source]?.closeOnFork = true }
            return .value(UInt64(source))
        }
        for i in target..<descriptorLimit where fixed || descriptors[i] == nil {
            if fixed { close(i) }
            Table.retain(handle.slot)
            if case .kqueue = node(source) { queueFDs += 1 }
            if hasLimits { Table.access { $0.commandLists.retain(handle.capability) } }
            descriptors[i] = Descriptor(slot: handle.slot, capability: handle.capability,
                                        closeOnExec: cloexec, closeOnFork: clofork)
            return .value(UInt64(i))
        }
        return .error(24)
    }

    private enum Lookup {
        case found(Node)
        // A hidden whiteout is absent for lookup. Creation can still
        // replace its slot, and undelete can remove that specific name.
        case missing(Directory, TemporaryFile.Name, whiteout: Int? = nil)
        case error(UInt64)
    }

    // Rewrite the remaining path in place for each symlink. A single
    // PATH_MAX buffer and a hop counter bound both stack and traversal.
    private struct Path {
        var bytes = InlineArray<1024, UInt8>(repeating: 0)
        var count: Int

        init(_ source: Span<UInt8>) {
            count = source.count
            for i in 0..<count { bytes[i] = source[i] }
        }

        mutating func replacePrefix(_ end: Int, with target: Span<UInt8>) -> Bool {
            let suffix = count - end
            guard target.count < bytes.count - suffix else { return false }
            // Preserve the slash before the suffix, including a trailing
            // slash which requires that the resolved target be a directory.
            if target.count > end {
                var i = suffix
                while i > 0 {
                    i -= 1
                    bytes[target.count + i] = bytes[end + i]
                }
            } else {
                for i in 0..<suffix { bytes[target.count + i] = bytes[end + i] }
            }
            for i in 0..<target.count { bytes[i] = target[i] }
            count = target.count + suffix
            return true
        }
    }

    private func lookup(_ address: UInt64, at fd: Int = -100, allowEmpty: Bool = false,
                        uid: UInt64, mkdir: Bool = false, changingName: Bool = false,
                        follow: Bool = true, beneath: Bool = false) -> Lookup {
        UserSpace.string(address, limit: 1024, tooLong: Lookup.error(63)) {
            resolve($0, at: fd, allowEmpty: allowEmpty, uid: uid, mkdir: mkdir,
                    changingName: changingName, follow: follow, beneath: beneath)
        } ?? .error(14)
    }

    private func resolve(_ source: Span<UInt8>, at fd: Int = -100, allowEmpty: Bool = false,
                         uid: UInt64, mkdir: Bool = false, changingName: Bool = false,
                         follow: Bool = true, beneath: Bool = false,
                         alias: (Int) -> Bool = { _ in false },
                         leaf: (Directory, Span<UInt8>) -> Void = { _, _ in }) -> Lookup {
        guard source.count < 1024 else { return .error(63) }
        if source.isEmpty && !allowEmpty { return .error(2) }
        // Restrict traversal through any limited dirfd even before
        // cap_enter. Absolute paths outside capability mode ignore dirfd.
        let relative = source.isEmpty || source[0] != 47
        let restricted = relative && fd >= 0 && fd < descriptors.count &&
            descriptors[fd]?.capability.restricted == true
        let beneath = beneath || capabilityMode || restricted
        if capabilityMode && fd == -100 { return .error(94) }
        var current = Node.dir(cwd)
        var searched = false
        if !source.isEmpty && source[0] == 47 {
            if beneath { return .error(93) } // ENOTCAPABLE
            current = .dir(root)
        } else if fd != -100 { // AT_FDCWD
            guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
                  let file = Table.file(handle.slot) else { return .error(9) }
            if !source.isEmpty && !handle.capability.allows(0x400) { return .error(93) }
            current = file.node
            searched = file.flags & 0x40000 != 0
        }

        // Directories have a single parent. Constrain each component and
        // every symlink expansion to the original directory when requested.
        let anchor = current
        var path = Path(source)
        var i = 0
        var links = 0
        while i < path.count {
            guard let dir = current.directory else { return .error(20) }
            if path.bytes[i] == 47 { i += 1; continue }
            if case .scratch(let index) = dir, Table.withVolume({ $0[index].name.count }) == 0 {
                return .error(2)
            }
            // O_SEARCH checked the starting directory at open time only.
            if !searched, let e = current.access(1, uid: uid, groups: groups) { return .error(e) }
            searched = false
            let start = i
            while i < path.count && path.bytes[i] != 47 { i += 1 }
            guard i - start <= 255 else { return .error(63) }
            let match: Node
            do {
                let name = path.bytes.span.extracting(start..<i)
                if beneath, current == anchor, name.equals("..") { return .error(93) }
                var next = i
                while next < path.count && path.bytes[next] == 47 { next += 1 }
                if changingName && next == path.count {
                    if name.equals(".") { return .error(22) }
                    if name.equals("..") { return .error(22) }
                }
                let boundary = name.equals("..") && (dir == root || dir == firstRoot)
                if case .scratch(let index) = dir, Table.withVolume({ $0[index].descriptorRoot }),
                   !name.equals("."), !name.equals("..") {
                    guard !beneath && root == .root && firstRoot == nil else { return .error(93) }
                    guard !changingName, !mkdir, i == path.count else { return .error(45) }
                    var number = 0
                    for j in 0..<name.count {
                        guard (48...57).contains(name[j]) else { return .error(2) }
                        number = number * 10 + Int(name[j] - 48)
                        if number >= descriptors.count { return .error(9) }
                    }
                    guard let target = node(number) else { return .error(9) }
                    guard alias(number) else { return .error(45) }
                    return .found(target)
                }
                #if NATIVE_DISK && !XFCE
                if let base = dir.baseIndex, NativeFiles.privateAccounts(base, name) { return .error(13) }
                #endif
                guard let raw = boundary ? current : dir.child(name) else {
                    if i == path.count || (mkdir && next == path.count) {
                        return .missing(dir, TemporaryFile.Name(name))
                    }
                    return .error(2)
                }
                let child = Self.mounted(raw)
                if case .temporary(let slot) = child {
                    let (hidden, linked) = Table.withVolume { ($0[slot].isWhiteout, $0[slot].linked) }
                    if hidden {
                        if i == path.count || (mkdir && next == path.count) {
                            return .missing(dir, TemporaryFile.Name(name), whiteout: slot)
                        }
                        return .error(2)
                    }
                    if !changingName || i < path.count, let linked { match = .temporary(linked) }
                    else { match = child }
                } else { match = child }
            }
            if match.isSymlink, i < path.count || (follow && !changingName && !mkdir) {
                #if MAC_BIBA
                guard match.biba.dominates(groups.biba.effective) else { return .error(13) }
                #endif
                guard links < 32 else { return .error(62) } // ELOOP
                links += 1
                let end = i
                guard let error = match.contents({ target -> UInt64 in
                    if target.isEmpty { return 2 } // namei_follow_link
                    return path.replacePrefix(end, with: target) ? 0 : 63
                })
                else { return .error(5) }
                if error != 0 { return .error(error) }
                // Relative targets start at the containing directory.
                if path.bytes[0] == 47 {
                    if beneath { return .error(93) }
                    current = .dir(root)
                }
                i = 0
            } else {
                // Keep the actual spelling of the resolved leaf. Its inode
                // alone cannot distinguish different hard links.
                if i == path.count && match.directory == nil {
                    leaf(dir, path.bytes.span.extracting(start..<i))
                }
                current = match
            }
        }
        // A slash-only path denotes the root itself, never a name in
        // its physical parent. This also covers a trailing symlink to /.
        if changingName && current.directory == root { return .error(16) }
        return .found(current)
    }

    // sys/mount.h fhandle_t: fsid_t (8) plus a filesystem-specific
    // struct fid (20). A release image remains immutable for this boot.
    // The public generation rejects stale handles after a new mount. It
    // confers no authority: every consumer independently requires root.
    #if NATIVE_DISK
    static var rootType: UInt64 { NativeFiles.active ? (NativeFiles.zfs ? 222 : 53) : 143 }
    #else
    static let rootType: UInt64 = 143
    #endif
    private static let handleGeneration = cpu_random()
    private static let tmpFSID: UInt64 = 135 << 32 | 3 // matches statfs

    // Hard links share the canonical image inode. Re-resolve its name in
    // the current namespace, so a covered vnode under /dev, /tmp, /data
    // or /var cannot be reached by manufacturing an image index.
    private func imageNode(_ inode: UInt64, uid: UInt64) -> Node? {
        guard inode >= 1024, inode - 1024 < UInt64(BaseImage.count) else { return nil }
        let index = Int(inode - 1024)
        return BaseImage.path(index) { path -> Node? in
            visiblePath(path) { name in
                guard case .found(let entry) = resolve(name, uid: uid, follow: false),
                      entry.mount == 1, entry.baseIndex == index, entry.inode == inode else { return nil }
                return entry
            }
        } ?? nil
    }

    #if PACKAGES && XFCE
    // Cache blocks can move during growth. Resolve the current physical
    // block to an inode and stable byte offset on every semaphore call.
    static func temporaryWord(block: Int, within: Int) -> (index: Int, offset: UInt64)? {
        guard block >= 0, block < DataVolume.cacheBlocks, within >= 0, within < DataVolume.slotBytes else { return nil }
        return Table.access { table in
            guard let i = table.disk.pool.blocks[block].owner, !Table.onDisk(i) else { return nil }
            let file = table.volume[i]
            guard file.largeTemporary && file.run.contains(block) else { return nil }
            let offset = (block - file.extent) * DataVolume.slotBytes + within
            return offset + 4 <= file.size ? (i, UInt64(offset)) : nil
        }
    }
    #endif

    // Issue a generation lazily, pinned to the inode, never to one of
    // its names. Reusing a slot resets its token but not the mount counter.
    static func temporaryGeneration(_ index: Int) -> UInt64 {
        Table.access { table in
            if table.volume[index].handleGeneration == 0 {
                repeat {
                    guard table.nextHandle != .max else { return 0 }
                    table.nextHandle += 1
                } while table.nextHandle == handleGeneration
                table.volume[index].handleGeneration = table.nextHandle ^ handleGeneration
            }
            return table.volume[index].handleGeneration
        }
    }

    private func visible(_ directory: Directory) -> Bool {
        if root == .root { return true }
        var current = directory
        // A temporary mount is either directly under / or under /var.
        for _ in 0..<(Table.withVolume { $0.count } + 3) {
            if current == root { return true }
            if current == .root { break }
            current = current.parent
        }
        return false
    }

    private func temporaryNode(_ inode: UInt64, generation: UInt64) -> Node? {
        if inode < 512 {
            let dir: Directory
            switch inode {
            case 15: dir = .tmp
            case 16: dir = .run
            case 17: dir = .varTmp
            case 18: dir = .log
            case 19: dir = .msgs
            default: return nil
            }
            guard generation == Self.handleGeneration, visible(dir) else { return nil }
            let present = dir.fixedPath { path in
                visiblePath(path) { name in
                    if case .found(.dir(let entry)) = resolve(name, uid: 0) { return entry == dir }
                    return false
                }
            }
            return present == true ? .dir(dir) : nil
        }
        let count = Table.withVolume { $0.count }
        guard inode - 512 < UInt64(count) else { return nil }
        let i = Int(inode - 512)
        guard !Table.onDisk(i), Table.withVolume({
            !$0[i].isWhiteout && $0[i].handleGeneration == generation && $0[i].linked == nil && $0[i].links > 0
        }) else { return nil }
        if Table.withVolume({ $0[i].isDirectory }) {
            return visible(.scratch(i)) ? .dir(.scratch(i)) : nil
        }
        // An inode may still be visible via another name after its first
        // name was unlinked or moved beyond the process root.
        if root == .root { return .temporary(i) }
        for j in 0..<count {
            let parent = Table.withVolume { volume -> Int? in
                guard volume[j].name.count > 0, j == i || volume[j].linked == i else { return nil }
                return volume[j].parent
            }
            if let parent, visible(.temporary(parent)) { return .temporary(i) }
        }
        return nil
    }

    private func getHandle(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let at = r.x8 == 564
        let flags = at ? UInt32(truncatingIfNeeded: r.x3) : (r.x8 == 160 ? 0x200 : 0)
        guard flags & ~0x2200 == 0 else { return .error(22) }
        guard uid == 0 else { return .error(1) }
        let dir = at ? Int(Int32(truncatingIfNeeded: r.x0)) : -100
        switch lookup(at ? r.x1 : r.x0, at: dir, uid: uid,
                      follow: flags & 0x200 == 0, beneath: flags & 0x2000 != 0) {
        case .error(let error): return .error(error)
        case .missing: return .error(2)
        case .found(let entry):
            let fsid, inode, generation: UInt64
            if entry.mount == 3 {
                guard Self.handleGeneration != 0 else { return .error(5) }
                fsid = Self.tmpFSID
                inode = entry.inode
                generation = entry.temporaryIndex.map(Self.temporaryGeneration) ?? Self.handleGeneration
                guard generation != 0 else { return .error(5) }
                guard temporaryNode(inode, generation: generation) == entry else { return .error(70) }
            } else {
                guard entry.mount == 1, let info = entry.metadata else { return .error(45) }
                guard let canonical = imageNode(info.inode, uid: uid)?.metadata,
                      canonical.mode == info.mode, canonical.size == info.size,
                      canonical.uid == info.uid, canonical.gid == info.gid else { return .error(70) }
                fsid = Self.rootType << 32 | 1
                inode = info.inode
                generation = Self.handleGeneration
            }
            guard Self.handleGeneration != 0 else { return .error(5) }
            return UserSpace.write(at ? r.x2 : r.x1, 28) { bytes in
                bytes.put(0, fsid)
                bytes.put(8, 20, width: 4) // fid_len and zero reserved field
                bytes.put(12, inode, width: 4)
                bytes.put(16, ~inode, width: 4)
                bytes.put(20, generation)
            } ? .value(0) : .error(14)
        }
    }

    private func handleLookup(_ address: UInt64, uid: UInt64) -> Lookup {
        guard let (fsid, header, pair, generation) = UserSpace.read(address, 28, { bytes in
            (Self.fileWord(bytes, 0), Self.fileWord(bytes, 8) & 0xffff_ffff,
             Self.fileWord(bytes, 12), Self.fileWord(bytes, 20))
        }) else { return .error(14) }
        guard uid == 0 else { return .error(1) }
        let inode = pair & 0xffff_ffff
        guard header == 20, pair >> 32 == ~inode & 0xffff_ffff, generation != 0 else { return .error(70) }
        if fsid == Self.tmpFSID {
            guard let entry = temporaryNode(inode, generation: generation) else { return .error(70) }
            return .found(entry)
        }
        guard fsid == Self.rootType << 32 | 1, generation == Self.handleGeneration,
              let entry = imageNode(inode, uid: uid) else { return .error(70) } // ESTALE
        return .found(entry)
    }

    func mountID(handle: UInt64, uid: UInt64) -> ResultCode {
        switch handleLookup(handle, uid: uid) {
        case .found(let entry): return .value(entry.mount)
        case .error(let error): return .error(error)
        case .missing: return .error(70)
        }
    }

    func mountID(path: UInt64, uid: UInt64 = 0) -> ResultCode {
        switch lookup(path, uid: uid) {
        case .found(let entry): return .value(entry.mount)
        case .missing: return .error(2)
        case .error(let error): return .error(error)
        }
    }

    func mountID(descriptor: UInt64) -> ResultCode {
        guard let entry = node(Int(Int32(truncatingIfNeeded: descriptor))) else { return .error(9) }
        #if NETWORK
        if case .inet = entry { return .error(9) }
        #if INTERFACES
        if case .control = entry { return .error(9) }
        #endif
        #endif
        #if NETWORK && LOCAL_SOCKETS
        if case .local = entry { return .error(9) }
        #endif
        if case .channel = entry { return .error(9) }
        return .value(entry.mount)
    }

    // The cache has its own internal ID for sync and quota operations.
    // Native desktop files are on the same device as the root directory.
    static func publicMount(_ id: UInt64) -> UInt64 {
        #if NATIVE_DISK && XFCE && PACKAGES
        if id == 4 && NativeDesktop.active { return 1 }
        #endif
        return id
    }

    static var dataMounted: Bool {
        #if STORAGE
        Table.access { $0.disk.mounted }
        #else
        false
        #endif
    }

    #if STORAGE
    static func mountData() -> Bool {
        Table.access { table in
            guard table.disk.mount(&table.volume, &table.bytes) else { return false }
            #if PACKAGES
            table.mountShellList()
            #if XFCE
            for i in table.disk.active where table.volume[i].name.count > 0 { table.insertName(i) }
            #endif
            #endif
            return true
        }
    }

    static var dataFailed: Bool { Table.access { $0.failed } }

    static var diskBufferBytes: UInt64 {
        Table.access { table in
            #if PACKAGES && XFCE
            return table.disk.pool.bufferBytes
            #else
            // The smaller snapshot formats retain every disk file in a
            // dedicated slot. Count just its populated sectors.
            guard table.disk.mounted else { return 0 }
            var used = 0
            for i in DataVolume.slots {
                used += (table.volume[i].size + 511) & ~511
            }
            return UInt64(used)
            #endif
        }
    }

    static func sync() -> Bool {
        #if PACKAGES
        Table.access { $0.flush() }
        #else
        Table.access { $0.commitPending() && !$0.failed }
        #endif
    }

    #if GRAPHICS && MULTIUSER
    // Only called by the unlocked local root desktop. Operate on one
    // literal name in /data, without interpreting any user path.
    private static func validNote(_ text: Span<UInt8>) -> Bool {
        for i in 0..<text.count where text[i] != 10 && !(32...126).contains(text[i]) { return false }
        return true
    }

    static func readNote(_ into: inout MutableSpan<UInt8>) -> ResultCode {
        guard dataMounted else { return .error(19) }
        guard let entry = Directory.data.child("notes.txt".utf8Span.span) else { return .error(2) }
        guard case .temporary(let i) = entry, entry.permissions?.uid == 0 else { return .error(13) }
        return Table.access { table in
            let size = table.volume[i].size
            guard size <= min(552, into.count) else { return .error(27) }
            #if PACKAGES && XFCE
            guard table.ensureResident(i) else { return .error(5) }
            #endif
            let start = table.payloadOffset(i)
            func read(_ text: Span<UInt8>) -> ResultCode {
                guard validNote(text) else { return .error(22) }
                for j in 0..<size { into[j] = text[j] }
                return .value(UInt64(size))
            }
            #if PACKAGES || (hasFeature(Embedded) && !STORAGE)
            return table.bytes.withBytes(start..<(start + size), read)
            #else
            return read(table.bytes.span.extracting(start..<(start + size)))
            #endif
        }
    }

    static func saveNote(_ text: Span<UInt8>) -> ResultCode {
        guard dataMounted else { return .error(19) }
        guard !dataFailed else { return .error(30) }
        guard text.count <= 552 else { return .error(27) }
        guard validNote(text) else { return .error(22) }
        let name = "notes.txt".utf8Span.span
        let i: Int
        if let entry = Directory.data.child(name) {
            guard case .temporary(let index) = entry, let attr = entry.permissions,
                  attr.uid == 0 && attr.mode & 0o200 != 0 else { return .error(13) }
            guard entry.size <= 552 else { return .error(27) }
            i = index
        } else {
            guard case .found(.temporary(let index)) = Filesystem(console: false).create(
                in: .data, name: TemporaryFile.Name(name), mode: 0o600, uid: 0, directory: false)
            else { return .error(28) }
            i = index
        }
        _ = Table.resize(i, 0)
        let result = Table.write(i, text, at: 0)
        return sync() ? result : .error(5)
    }
    #endif

    var dataUsage: (used: Int, capacity: Int, slotBytes: Int) { usage(disk: true) }

    #if PACKAGES && XFCE
    static var usedBlocks: Int {
        Table.access { $0.disk.usage($0.volume.span).blocks }
    }

    // Large tmpfs files and resident disk files share the cache. Charge
    // each resident run once. Scanning the cache avoids walking the entire
    // on-disk namespace, including files with no resident data.
    static var temporaryBlocks: (used: Int, available: Int) {
        Table.access { table in
            let canEvict = DataVolume.expanded && table.disk.mounted && !table.failed
            let blocks = table.disk.pool.blocks.span
            let files = table.volume.span
            var used = 0, available = DataVolume.cacheBlocks
            var cursor = 0
            while cursor < DataVolume.cacheBlocks {
                guard let i = blocks[cursor].owner else { cursor += 1; continue }
                let file = files[i]
                let n = file.run.count
                precondition(n > 0 && file.extent == cursor)
                cursor += n
                if file.largeTemporary {
                    if file.reusable(i) { continue }
                    used += n
                } else if canEvict {
                    // Match DataVolume.evict after a successful flush.
                    if file.reusable(i) || (file.name.count != 0 && !file.pinned(i) && !table.disk.quotaFile(i)) {
                        continue
                    }
                } else if !DataVolume.expanded && file.reusable(i) {
                    continue
                }
                available -= n
            }
            // Unused inline bytes are private to each slot and cannot
            // contribute to another file's growth.
            var entries = table.inodes()
            while let i = entries.next() {
                let file = files[i]
                if !file.largeTemporary && file.size > 0 && !file.reusable(i) {
                    used += PackagePool.count(file.size)
                }
            }
            return (used, available)
        }
    }
    #endif
    #endif

    #if NATIVE_DISK && !STORAGE
    static var temporaryPages: (used: Int, available: Int) {
        Table.access { table in
            var used = 0
            for i in 0..<table.volume.count where !table.volume[i].reusable(i) {
                used += (table.volume[i].size + 4095) / 4096
            }
            return (used, UserSpace.free)
        }
    }
    #endif
    var temporaryUsage: (used: Int, capacity: Int, slotBytes: Int) { usage(disk: false) }

    // Accounting and user tracing pin an inode across rename and unlink.
    // The owner must close the reference on disable or teardown.
    struct KernelLog {
        private var index: Int?
        var enabled: Bool { index != nil }

        mutating func configure(_ path: UInt64, fs: borrowing Filesystem, uid: UInt64) -> ResultCode {
            guard uid == 0 else { return .error(1) }
            if path == 0 { close(); return .value(0) }
            return open(path, fs: fs, uid: uid, readWrite: false)
        }

        mutating func open(_ path: UInt64, fs: borrowing Filesystem, uid: UInt64, readWrite: Bool,
                           audit: Bool = false) -> ResultCode {
            switch fs.lookup(path, uid: uid, follow: audit) {
            case .missing: return .error(2)
            case .error(let e): return .error(e)
            case .found(let node):
                if node.directory != nil { return .error(21) }
                if node.isSymlink { return .error(31) }
                guard node.mode & 0o170000 == 0o100000 else { return .error(audit ? 22 : 13) }
                if let e = node.access(readWrite ? 6 : 2, uid: uid, groups: fs.groups) { return .error(e) }
                guard case .temporary(let i) = node else { return .error(30) }
                guard FileTime.now != nil else { return .error(5) }
                Table.access { table in
                    table.volume[i].opens += 1
                    table.report(i, Inotify.open)
                }
                close()
                index = i
                return .value(0)
            }
        }

        mutating func close() {
            guard let i = index else { return }
            Table.access { table in
                table.report(i, Inotify.closeWrite)
                table.unpin(i)
            }
            index = nil
        }

        func append(_ record: Span<UInt8>) -> Bool {
            guard let i = index else { return false }
            #if STORAGE
            if Table.onDisk(i) && Filesystem.dataFailed { return false }
            #endif
            // Table.write checks space for the entire record before it
            // modifies the file. A full log cannot prevent process exit.
            let end = Table.withVolume { $0[i].size }
            guard case .value = Table.write(i, record, at: end) else { return false }
            #if STORAGE
            if Table.onDisk(i) { return Table.access { $0.commitPending() } }
            #endif
            return true
        }
    }

    private func usage(disk: Bool) -> (used: Int, capacity: Int, slotBytes: Int) {
        Table.access { table in
            #if PACKAGES && XFCE
            if disk {
                return (table.disk.usage(table.volume.span).files, DataVolume.records, Table.diskCapacity)
            }
            #endif
            var used = 0, count = 0
            var entries = table.inodes(disk: disk)
            while let i = entries.next() {
                count += 1
                if !table.volume[i].reusable(i) { used += 1 }
            }
            #if PACKAGES && XFCE
            count = DataVolume.temporaryCount
            #endif
            return (used, count, disk ? Table.diskCapacity : Table.volatileCapacity)
        }
    }

    private mutating func setWorkingDirectory(_ dir: Directory) {
        cwd.pin(-1)
        dir.pin(1)
        cwd = dir
    }

    private mutating func changeRoot(_ entry: Node, uid: UInt64) -> ResultCode {
        guard uid == 0 else { return .error(1) }
        guard let dir = entry.directory else { return .error(20) }
        if let e = entry.access(1, uid: uid, groups: groups) { return .error(e) }
        // kern.chroot_allow_open_directories = 1. As in FreeBSD, neither
        // cwd nor any open descriptor is implicitly changed by chroot.
        if root != .root {
            for fd in 0..<descriptors.count where node(fd)?.directory != nil { return .error(1) }
        }
        if firstRoot == nil { firstRoot = dir; dir.pin(1) }
        root.pin(-1)
        dir.pin(1)
        root = dir
        return .value(0)
    }

    // Return the namespace-relative name. FreeBSD fullpath also stops at
    // the global root for a retained cwd or fd outside the current root.
    private func visiblePath<T>(_ path: Span<UInt8>, _ body: (Span<UInt8>) -> T) -> T {
        if root == .root { return body(path) }
        let offset = root.fixedPath { prefix in
            guard path.count >= prefix.count else { return 0 }
            for i in 0..<prefix.count where prefix[i] != path[i] { return 0 }
            return path.count == prefix.count || path[prefix.count] == 47 ? prefix.count : 0
        } ?? 0
        if offset == path.count { return body("/".utf8Span.span) }
        return body(path.extracting(offset..<path.count))
    }

    private func realpath(_ r: UserFrame, fd: Int, uid: UInt64) -> ResultCode {
        guard UInt32(truncatingIfNeeded: r.x4) == 0 else { return .error(22) }
        var parent = Directory.root
        var name = TemporaryFile.Name()
        let resolved = UserSpace.string(r.x1, limit: 1024, tooLong: Lookup.error(63)) { path in
            resolve(path, at: fd, uid: uid, leaf: { dir, component in
                parent = dir
                name = TemporaryFile.Name(component)
            })
        }
        // Release the input borrow before writing to a possibly aliased buffer.
        switch resolved ?? .error(14) {
        case .error(let e): return .error(e)
        case .missing: return .error(2)
        case .found(let entry):
            // FreeBSD vn_fullpath_hardlink_any uses EINVAL below two
            // bytes and ENOMEM for a path too long for the supplied buffer.
            guard r.x3 >= 2 else { return .error(22) }
            return copyPath(entry.directory ?? parent, leaf: name, address: r.x2,
                            capacity: min(r.x3, 1024), short: 12)
        }
    }

    private func copyPath(_ directory: Directory, leaf: TemporaryFile.Name = .init(),
                          address: UInt64, capacity: UInt64, short: UInt64) -> ResultCode {
        func copy(_ name: Span<UInt8>) -> ResultCode {
            let slash = leaf.count > 0 && name.count > 1
            let start = name.count + (slash ? 1 : 0)
            let size = UInt64(start + leaf.count + 1)
            guard capacity >= size else { return .error(short) }
            return UserSpace.write(address, size) { output in
                for i in 0..<name.count { output[i] = name[i] }
                if slash { output[name.count] = 47 }
                for i in 0..<leaf.count { output[start + i] = leaf.bytes[i] }
                output[start + leaf.count] = 0
            } ? .value(0) : .error(14)
        }
        return directoryPath(directory, copy)
    }

    private func directoryPath(_ directory: Directory, _ copy: (Span<UInt8>) -> ResultCode) -> ResultCode {
        if directory == root { return copy("/".utf8Span.span) }
        if let result = directory.fixedPath({ visiblePath($0, copy) }) { return result }
        // Build backwards in a fixed buffer. Follow the current parent
        // chain so renaming an ancestor is reflected in descendants' cwd.
        var buffer = InlineArray<1024, UInt8>(repeating: 0)
        var start = buffer.count
        var dir = directory
        while dir != root, case .scratch(let index) = dir {
            let name = Table.withVolume { $0[index].name }
            guard name.count > 0 else { return .error(2) }
            guard name.count + 1 <= start else { return .error(63) }
            start -= name.count + 1
            buffer[start] = 47
            for i in 0..<name.count { buffer[start + 1 + i] = name.bytes[i] }
            dir = dir.parent
        }
        if dir == root { return copy(buffer.span.extracting(start..<buffer.count)) }
        let fits = dir.fixedPath { prefix in
            guard start > prefix.count else { return false }
            start -= prefix.count
            for i in 0..<prefix.count { buffer[start + i] = prefix[i] }
            return true
        }
        guard fits == true else { return .error(63) }
        return visiblePath(buffer.span.extracting(start..<buffer.count), copy)
    }

    private func create(in dir: Directory, name: TemporaryFile.Name, mode: UInt64,
                        uid: UInt64, directory: Bool, replacing whiteout: Int? = nil,
                        regular: Bool = false, alias: Bool = false, linkSize: Int = 0) -> Lookup {
        let parent: Int
        #if NATIVE_DISK && PACKAGES && XFCE
        if NativeDesktop.active && dir == .data && name.bytes.span.extracting(0..<name.count).equals(".swiftbsd") {
            return .error(13)
        }
        #endif
        if let writable = dir.writableParent { parent = writable }
        else {
            #if NATIVE_DISK
            if regular || directory, whiteout == nil,
               let base = dir.baseIndex, NativeFiles.writable {
                let leaf = name.bytes.span.extracting(0..<name.count)
                #if PACKAGES && XFCE
                let packageState = dir.mergedParent.map {
                    (DataVolume.accountParent($0) && DataVolume.Account(leaf, temporary: true) != nil) ||
                    (directory && DataVolume.stateDirectory($0, child: leaf))
                } == true
                #else
                let packageState = false
                #endif
                if !packageState {
                    if let e = Node.dir(dir).access(3, uid: uid, groups: groups) { return .error(e) }
                    guard uid < UInt32.max && groups.effective < UInt32.max else { return .error(22) }
                    guard let index = NativeFiles.create(base, leaf, mode: mode & ~mask & 0o777,
                                                         uid: uid, gid: groups.effective, folder: directory)
                    else { return .error(5) }
                    return directory ? .found(.dir(.base(index))) : .found(.base(index))
                }
            }
            #endif
            #if PACKAGES && XFCE
            guard let candidate = dir.mergedParent else { return .error(30) }
            let leaf = name.bytes.span.extracting(0..<name.count)
            if DataVolume.accountParent(candidate) {
                guard regular, let account = DataVolume.Account(leaf, temporary: true) else { return .error(30) }
                guard account.accepts(FilePermissions(uid: uid, gid: groups.effective, mode: mode & ~mask & 0o777))
                else { return .error(13) }
            } else {
                guard directory, DataVolume.stateDirectory(candidate, child: leaf) else { return .error(30) }
            }
            parent = candidate
            #else
            return .error(30)
            #endif
        }
        guard uid < UInt32.max && groups.effective < UInt32.max else { return .error(22) }
        if let e = Node.dir(dir).access(3, uid: uid, groups: groups) { return .error(e) }
        return Table.access { table in
            let disk = Table.onDisk(parent)
            #if PACKAGES
            if disk && table.disk.accounting { table.releaseMappedQuotas() }
            #endif
            // All fallible permission checks are complete. A whiteout
            // cannot be open, mapped or linked, so it guarantees space.
            if let whiteout { table.volume[whiteout] = TemporaryFile() }
            var entries = table.inodes(disk: disk, creating: true)
            while let i = entries.next() {
                guard table.volume[i].reusable(i) else { continue }
                #if NATIVE_DISK && PACKAGES && XFCE
                if disk && NativeDesktop.active && !NativeDesktop.reserve(i) { return .error(28) }
                #endif
                #if PACKAGES
                var changes = DataQuota.Changes(repeating: nil)
                if disk && table.disk.accounting && !alias {
                    let owner = FilePermissions(uid: uid, gid: groups.effective)
                    if let e = table.prepare(&changes, owner: owner, blocks: DataQuota.blocks(linkSize),
                                             inodes: 1, uid: uid) { return .error(e) }
                }
                #if XFCE
                if disk {
                    #if NATIVE_DISK
                    if NativeDesktop.active { NativeDesktop.reuse(i) }
                    #endif
                    table.disk.discard(i, &table.volume)
                } else { table.discardTemporary(i) }
                #endif
                #endif
                table.changed(i)
                table.volume[i] = TemporaryFile()
                #if PACKAGES && XFCE
                if linkSize > 0 {
                    // reserve() can publish a snapshot. Neither the name nor
                    // a quota charge may precede a successful reservation.
                    if let e = table.reserve(i, linkSize) { return .error(e) }
                    table.changed(i, payload: true)
                }
                #endif
                #if PACKAGES
                if disk && table.disk.accounting && !alias { table.publish(changes) }
                #endif
                if !disk { table.attributes.clear(i) }
                table.volume[i].name = name
                table.volume[i].parent = parent
                table.volume[i].isDirectory = directory
                #if PACKAGES && XFCE
                if disk { table.insertName(i) }
                #endif
                if !disk && parent >= 0 {
                    let device = table.volume[parent].device
                    table.volume[i].device = device
                }
                #if MAC_BIBA
                table.volume[i].biba = groups.biba.effective
                #endif
                var bits = mode & ~mask & (directory ? 0o1777 : 0o777)
                if !disk {
                    let inherited = table.attributes[acl: parent].defaults
                    if !inherited.empty {
                        // UFS intersects the already umask-filtered mode with the
                        // inherited ACL. Only directories copy the default list.
                        bits &= ~UInt64(0o777) | inherited.mode
                        table.attributes[acl: i].access = inherited
                        if directory { table.attributes[acl: i].defaults = inherited }
                    }
                }
                table.volume[i].attributes = FilePermissions(uid: uid, gid: groups.effective, mode: bits)
                #if PACKAGES
                let recordTimes = true
                #else
                let recordTimes = !disk
                #endif
                if recordTimes, let now = FileTime.now {
                    table.volume[i].times = FileTimes(access: now, modified: now, changed: now, birth: now)
                    if parent >= 0 {
                        #if PACKAGES && XFCE
                        if disk { table.changed(parent) }
                        #endif
                        table.volume[parent].times.touch(now)
                    }
                }
                #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                if let k = table.fatIndex(parent) {
                    guard regular && !alias && !directory else { table.volume[i] = TemporaryFile(); return .error(45) }
                    let leaf = name.bytes.span.extracting(0..<name.count)
                    guard table.ready(k), let result = table.fat[k]!.create(leaf) else {
                        table.volume[i] = TemporaryFile()
                        return .error(5)
                    }
                    table.volume[i].fatEntry = result
                    let options = table.mounts[k]!.request
                    table.volume[i].attributes = FilePermissions(uid: options.uid ?? 0, gid: options.gid ?? 0,
                                                                mode: (options.fileMask ?? 0o644) & 0o666)
                }
                #endif
                table.volume[i].size = 0
                if !disk { table.notify.send(parent, Inotify.create, directory: directory, name: name) }
                return .found(directory ? .dir(.scratch(i)) : .temporary(i))
            }
            return .error(28) // ENOSPC
        }
    }

    // kern_linkat and kern_fhlinkat share the destination operation.
    // link follows the source symlink. linkat does so only when requested.
    private func hardLink(_ r: UserFrame, fd: Int, uid: UInt64) -> ResultCode {
        let source: Lookup
        let path: UInt64
        let destination: Int
        switch r.x8 {
        case 565, 566:
            guard uid == 0 else { return .error(1) }
            source = handleLookup(r.x0, uid: uid)
            path = r.x8 == 565 ? r.x1 : r.x2
            destination = r.x8 == 565 ? -100 : Int(Int32(truncatingIfNeeded: r.x1))
        case 495:
            let flags = UInt32(truncatingIfNeeded: r.x4)
            guard flags & ~0x6400 == 0 else { return .error(22) }
            source = UserSpace.string(r.x1, limit: 1024, tooLong: Lookup.error(63)) { name in
                let result = resolve(name, at: fd, allowEmpty: flags & 0x4000 != 0, uid: uid,
                                     follow: flags & 0x400 != 0, beneath: flags & 0x2000 != 0)
                if name.isEmpty, uid != 0, case .found = result { return .error(1) }
                return result
            } ?? .error(14)
            path = r.x3
            destination = Int(Int32(truncatingIfNeeded: r.x2))
        default:
            source = lookup(r.x0, uid: uid)
            path = r.x1
            destination = -100
        }
        let entry: Node
        switch source {
        case .missing: return .error(2)
        case .error(let e): return .error(e)
        case .found(let node): entry = node
        }
        guard entry.directory == nil else { return .error(1) }
        #if MAC_BIBA
        guard groups.biba.effective.dominates(entry.biba) else { return .error(13) }
        #endif
        switch lookup(path, at: destination, uid: uid, follow: false) {
        case .found: return .error(17)
        case .error(let e): return .error(e)
        case .missing(let dir, let name, let whiteout):
            guard Node.dir(dir).mount == entry.mount else { return .error(18) }
            #if NATIVE_DISK
            if case .base(let i) = entry, let info = NativeFiles.stat(i) {
                guard let parent = dir.baseIndex, whiteout == nil else { return .error(18) }
                guard !entry.isSymlink else { return .error(45) }
                guard uid == 0 || uid == info.uid else { return .error(1) }
                guard info.links < 32767 else { return .error(31) }
                if let error = Node.dir(dir).access(3, uid: uid, groups: groups) { return .error(error) }
                guard NativeFiles.editable(i, directory: false) else { return .error(30) }
                let leaf = name.bytes.span.extracting(0..<name.count)
                return NativeFiles.link(i, in: parent, leaf) != nil ? .value(0) : .error(5)
            }
            #endif
            guard case .temporary(let i) = entry else { return .error(entry.mount == 1 ? 30 : 45) }
            #if PACKAGES && XFCE
            if Table.onDisk(i) && (entry.isSymlink || Table.withVolume({ DataVolume.accountParent($0[i].parent) })) {
                return .error(45)
            }
            #else
            guard !Table.onDisk(i) else { return .error(45) }
            #endif
            // Preserve the existing owner-only hard link policy.
            if let error = Table.withVolume({ volume -> UInt64? in
                guard volume[i].links > 0 else { return 2 }
                #if NETWORK && LOCAL_SOCKETS
                if volume[i].socket { return 45 }
                #endif
                return uid == 0 || uid == volume[i].attributes.uid ? nil : 1
            }) { return .error(error) }
            switch create(in: dir, name: name, mode: 0, uid: uid, directory: false, replacing: whiteout, alias: true) {
            case .error(let e): return .error(e)
            case .found(.temporary(let new)):
                Table.access { table in
                    table.volume[new].linked = i
                    #if PACKAGES && XFCE
                    table.changed(i)
                    #endif
                    table.volume[i].aliases += 1
                    if let now = FileTime.now { table.volume[i].times.changed = now }
                    table.notify.send(i, Inotify.attrib, directory: false)
                }
                return .value(0)
            default: return .error(5)
            }
        }
    }

    private func symlink(_ address: UInt64, path: UInt64, at fd: Int, uid: UInt64) -> ResultCode {
        // Copy the target verbatim, including relative or dangling names.
        // Creation reserves space and quota for the entire target before
        // publishing the name. No user pointer survives this call.
        UserSpace.string(address, limit: 1024, tooLong: ResultCode.error(63)) { target in
            switch lookup(path, at: fd, uid: uid, follow: false) {
            case .found: return .error(17)
            case .error(let error): return .error(error)
            case .missing(let dir, let name, let whiteout):
                #if NATIVE_DISK
                if let parent = dir.baseIndex, Node.dir(dir).mount == 1, whiteout == nil {
                    guard !target.isEmpty, uid < UInt32.max, groups.effective < UInt32.max else { return .error(22) }
                    if let error = Node.dir(dir).access(3, uid: uid, groups: groups) { return .error(error) }
                    let leaf = name.bytes.span.extracting(0..<name.count)
                    return NativeFiles.symlink(parent, leaf, target, uid: uid, gid: groups.effective) != nil
                        ? .value(0) : .error(5)
                }
                #endif
                #if PACKAGES
                // Only the persistent format requires a nonempty target.
                if target.isEmpty, let parent = dir.temporaryParent, Table.onDisk(parent) { return .error(22) }
                #else
                if let parent = dir.temporaryParent, Table.onDisk(parent) {
                    return .error(45) // Data v1 stores only regular files and directories.
                }
                #endif
                switch create(in: dir, name: name, mode: 0o777, uid: uid, directory: false, replacing: whiteout, linkSize: target.count) {
                case .error(let error): return .error(error)
                case .found(.temporary(let i)):
                    return Table.access { table in
                        let start = table.payloadOffset(i)
                        for j in 0..<target.count { table.bytes[start + j] = target[j] }
                        table.volume[i].size = target.count
                        table.volume[i].isSymlink = true
                        return .value(0)
                    }
                default: return .error(5)
                }
            }
        } ?? .error(14)
    }

    // Removing an entry requires write and search on its parent. On a
    // sticky directory only root, the directory owner or the entry owner
    // may remove it. The file's own write bit does not control unlink.
    private func removalError(_ index: Int, uid: UInt64, replacing: Bool = false) -> UInt64? {
        if Self.protectsMount(index) { return 16 }
        #if PACKAGES
        if Table.access({ $0.disk.quotaFile(index) }) { return 16 }
        #endif
        #if PACKAGES && XFCE
        if !replacing && Table.withVolume({ files in
            let file = files[index]
            return DataVolume.accountParent(file.parent) &&
                DataVolume.Account(file.name.bytes.span.extracting(0..<file.name.count), temporary: true) == nil
        }) { return 30 }
        #endif
        #if MAC_BIBA
        if !groups.biba.effective.dominates(Node.temporary(index).biba) { return 13 }
        #endif
        return deletionPermission(index, uid: uid)
    }

    private func deletionPermission(_ index: Int, uid: UInt64) -> UInt64? {
        let (parent, owner) = Table.withVolume { ($0[index].parent, $0[$0[index].linked ?? index].attributes.uid) }
        let dir = Node.dir(.temporary(parent))
        if let e = dir.access(3, uid: uid, groups: groups) { return e }
        if uid == 0 || uid == owner || dir.mode & 0o1000 == 0 { return nil }
        if dir.permissions?.uid == uid { return nil }
        return 1
    }

    private static func empty(_ index: Int) -> Bool {
        Table.access { table in
            #if PACKAGES && XFCE
            if Table.onDisk(index) { return table.childCounts(index).bytes == 0 }
            #endif
            var entries = table.inodes(disk: Table.onDisk(index))
            while let i = entries.next() {
                if table.volume[i].parent == index && table.volume[i].name.count > 0 { return false }
            }
            return true
        }
    }

    #if NATIVE_DISK
    #if !XFCE
    private func publishAccount(_ source: Int, replacing id: Int, uid: UInt64) -> ResultCode? {
        guard let account = NativeFiles.accountTarget(id) else { return nil }
        guard uid == 0, NativeFiles.writable else { return .error(30) }
        // flopen(3) keeps the previous database locked across rename.
        // Check again on close because O_EMPTY_PATH can reopen a held fd.
        if NativeFiles.pinned(id) { return .error(16) }
        let keepOld = NativeFiles.owns(id) && Table.access { $0.hasOtherDescription(.base(id)) }
        return NativeFiles.publishAccount(source, replacing: id, account: account, keepOld: keepOld)
    }
    #endif

    private enum NativeRemoval { case unlink, move, replace }
    private func nativeRemoval(_ entry: Node, uid: UInt64, operation: NativeRemoval = .unlink) -> UInt64? {
        // Removing or renaming a symlink changes its parent's directory
        // entry. Never follow the target or grant write access to it.
        guard let i = entry.baseIndex, let info = NativeFiles.stat(i),
              NativeFiles.editable(i, directory: entry.directory != nil, metadataOnly: true) else { return 30 }
        let parent = Node.dir(info.parent == BaseImage.root ? .root : .base(info.parent))
        if let e = parent.access(3, uid: uid, groups: groups) { return e }
        if uid != 0 && uid != info.uid && parent.mode & 0o1000 != 0 && parent.metadata?.uid != uid { return 1 }
        if operation == .move { return nil }
        // A descriptor or shared mapping still needs the old disk vnode.
        // An executing ELF has already been copied into user pages.
        if NativeFiles.pinned(i) { return 16 }
        return Table.access { table in
            if operation != .replace || info.links != 1,
               let file = entry.executableFile, table.running(file) { return 26 }
            for index in 0..<table.files.count where table.files[index]?.node == entry { return 16 }
            return nil
        }
    }
    #endif

    private func remove(_ entry: Node, directory: Bool, pinned: Node?, uid: UInt64) -> ResultCode {
        #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
        if let i = entry.temporaryIndex, Table.access({ $0.fatIndex(i) != nil }) { return .error(45) }
        #endif
        if directory && entry.directory == nil { return .error(20) }
        if !directory && entry.directory != nil { return .error(1) }
        // Hard links may name the same vnode through different slots.
        if let pinned, pinned.mount != entry.mount || pinned.inode != entry.inode {
            return .error(11) // EDEADLK
        }
        #if NATIVE_DISK
        if let i = entry.baseIndex, NativeFiles.owns(i) {
            if let error = nativeRemoval(entry, uid: uid) { return .error(error) }
            if let dir = entry.directory {
                var empty = true
                dir.visit { name, _ in
                    if name.equals(".") || name.equals("..") { return true }
                    empty = false
                    return false
                }
                if !empty { return .error(66) }
            }
            return NativeFiles.remove(i, folder: directory) ? .value(0) : .error(5)
        }
        #endif
        #if PACKAGES && XFCE
        // pkg tries to prune ancestors while uninstalling a port. Check
        // both halves of the merged directory before deciding whether
        // its immutable backing prevents removal of an empty directory.
        if case .dir(.base) = entry, let dir = entry.directory, dir.writableParent != nil,
           dir.parent.writableParent != nil {
            if let e = Node.dir(dir.parent).access(3, uid: uid, groups: groups) { return .error(e) }
            var empty = true
            dir.visit { name, _ in
                if name.equals(".") || name.equals("..") { return true }
                empty = false
                return false
            }
            if !empty { return .error(66) } // ENOTEMPTY
        }
        #endif
        guard let index = entry.temporaryIndex else { return .error(30) }
        if let e = removalError(index, uid: uid) { return .error(e) }
        if directory && !Self.empty(index) { return .error(66) } // ENOTEMPTY
        // An open fd or a cwd still pins the slot. Once unlinked it
        // cannot be used to create children or reach a recycled parent.
        Table.access { table in
            #if PACKAGES
            if table.disk.accounting && table.volume[index].linked == nil && table.volume[index].links == 1 &&
                table.volume[index].opens == 0 { table.retire(index) }
            #endif
            table.removing(index)
        }
        Table.edit(index, changingName: true) { volume in
            let parent = volume[index].parent
            if !Table.onDisk(index), let now = FileTime.now {
                if parent >= 0 { volume[parent].times.touch(now) }
                let inode = volume[index].linked ?? index
                volume[inode].times.changed = now
            }
            if let target = volume[index].linked {
                volume[target].aliases -= 1
                volume[index].linked = nil
            }
            volume[index].name.count = 0
            volume[index].parent = -1
        }
        return .value(0)
    }

    // An exchange needs this check for each directory independently.
    // Moving either one underneath itself would create a parent cycle.
    private func moveError(_ index: Int, to parent: Int, uid: UInt64) -> UInt64? {
        var ancestor = parent
        while ancestor >= 0 {
            if ancestor == index { return 22 }
            ancestor = Table.withVolume { $0[ancestor].parent }
        }
        if Table.withVolume({ $0[index].parent }) == parent { return nil }
        return Node.dir(.scratch(index)).access(2, uid: uid, groups: groups)
    }

    private func rename(_ source: Lookup, _ target: Lookup, uid: UInt64, flags: UInt32) -> ResultCode {
        let exchange = flags == 2
        let from: Node
        switch source {
        case .missing: return .error(2)
        case .error(let e): return .error(e)
        case .found(let entry): from = entry
        }
        #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
        if let i = from.temporaryIndex, Table.access({ $0.fatIndex(i) != nil }) { return .error(45) }
        #endif
        #if NATIVE_DISK
        if let i = from.baseIndex, NativeFiles.stat(i) != nil {
            if let error = nativeRemoval(from, uid: uid, operation: .move) { return .error(error) }
            let name: TemporaryFile.Name
            let parent: Int
            var replace: Int?
            var oldText: ExecutableFile?
            switch target {
            case .error(let error): return .error(error)
            case .missing(let dir, let leaf, let whiteout):
                if exchange { return .error(2) }
                guard Node.dir(dir).mount == from.mount, let destination = dir.baseIndex,
                      whiteout == nil, dir.writableParent == nil else { return .error(18) }
                if let error = Node.dir(dir).access(3, uid: uid, groups: groups) { return .error(error) }
                parent = destination
                name = leaf
            case .found(let node):
                if flags == 1 { return .error(17) }
                guard node.mount == from.mount else { return .error(18) }
                if node.inode == from.inode { return .value(0) }
                if exchange { return .error(45) }
                if from.directory == nil && node.directory != nil { return .error(21) }
                if from.directory != nil && node.directory == nil { return .error(20) }
                #if !XFCE
                if let id = node.baseIndex, let result = publishAccount(i, replacing: id, uid: uid) {
                    return result
                }
                #endif
                guard let id = node.baseIndex, let info = NativeFiles.stat(id),
                      let leaf = NativeFiles.name(id) else { return .error(30) }
                if let error = nativeRemoval(node, uid: uid, operation: .replace) { return .error(error) }
                if info.links == 1 { oldText = node.executableFile }
                if let directory = node.directory {
                    var empty = true
                    directory.visit { component, _ in
                        if component.equals(".") || component.equals("..") { return true }
                        empty = false
                        return false
                    }
                    if !empty { return .error(66) }
                }
                parent = info.parent
                name = leaf
                replace = id
            }
            if from.directory != nil {
                var ancestor = parent
                while let info = NativeFiles.stat(ancestor) {
                    if ancestor == i { return .error(22) }
                    ancestor = info.parent
                }
            }
            guard NativeFiles.rename(i, to: name, replacing: replace, into: parent) else { return .error(5) }
            if let oldText {
                // Only after commit may a new file reuse this inode.
                // Keep every process slot occupied across fork and exit.
                Table.access { table in
                    for slot in 0..<table.images.count where table.images[slot] == oldText {
                        table.images[slot] = .detached
                    }
                }
            }
            return .value(0)
        }
        #endif
        guard let index = from.temporaryIndex else { return .error(30) }
        if let e = removalError(index, uid: uid) { return .error(e) }
        let parent: Int
        let name: TemporaryFile.Name
        var replaced: Int?
        switch target {
        case .error(let e): return .error(e)
        case .missing(let dir, let newName, let whiteout):
            if exchange { return .error(2) }
            guard let destination = dir.writableParent else { return .error(30) }
            if let e = Node.dir(dir).access(3, uid: uid, groups: groups) { return .error(e) }
            parent = destination
            name = newName
            replaced = whiteout
        case .found(let entry):
            if flags == 1 { return .error(17) } // AT_RENAME_NOREPLACE, even for the same vnode
            #if PACKAGES && XFCE
            if case .base(let image) = entry {
                // pkg extracts to a sibling temporary file, then publishes
                // it with rename(2). Existing open base descriptors retain
                // their immutable image. Unlink reveals the base name again.
                guard !exchange, Table.onDisk(index), let info = BaseImage.stat(image),
                      let overlay = DataVolume.localParent(info.parent, merging: true),
                      DataVolume.accountParent(overlay) || DataVolume.localParent(info.parent) != nil
                else { return .error(30) }
                guard from.directory == nil else { return .error(20) }
                if let e = Node.dir(.base(info.parent)).access(3, uid: uid, groups: groups) { return .error(e) }
                guard let leaf = BaseImage.path(image, { path -> TemporaryFile.Name in
                    var first = path.count
                    while first > 0 && path[first - 1] != 47 { first -= 1 }
                    return TemporaryFile.Name(path.extracting(first..<path.count))
                }) else { return .error(5) }
                parent = overlay
                name = leaf
                break
            }
            #endif
            guard let old = entry.temporaryIndex else { return .error(30) }
            if old == index { return .value(0) }
            if Table.withVolume({ ($0[old].linked ?? old) == ($0[index].linked ?? index) }) { return .value(0) }
            if !exchange {
                if from.directory == nil && entry.directory != nil { return .error(21) }
                if from.directory != nil && entry.directory == nil { return .error(20) }
            }
            if let e = removalError(old, uid: uid, replacing: true) { return .error(e) }
            if !exchange && entry.directory != nil && !Self.empty(old) { return .error(66) }
            (parent, name) = Table.withVolume { ($0[old].parent, $0[old].name) }
            replaced = old
        }
        #if PACKAGES && XFCE
        if Table.withVolume({ files in
            let item = files[index]
            if !DataVolume.accountParent(parent) && !DataVolume.accountParent(item.parent) { return false }
            guard uid == 0, !exchange, parent == item.parent, !item.isDirectory, !item.isSymlink,
                  item.linked == nil, item.aliases == 0,
                  let source = DataVolume.Account(item.name.bytes.span.extracting(0..<item.name.count), temporary: true),
                  let account = DataVolume.Account(name.bytes.span.extracting(0..<name.count), temporary: false),
                  source == account, account.accepts(item.attributes) else { return true }
            return false
        }) { return .error(30) }
        #endif
        guard Table.onDisk(parent) == Table.onDisk(index) else { return .error(18) } // EXDEV
        if !Table.onDisk(index) && from.mount != Node.dir(.temporary(parent)).mount { return .error(18) }
        if from.directory != nil, let e = moveError(index, to: parent, uid: uid) { return .error(e) }
        if exchange, let other = replaced {
            if Table.onDisk(index) { return .error(45) }
            let (directory, destination) = Table.withVolume { ($0[other].isDirectory, $0[index].parent) }
            if directory, let e = moveError(other, to: destination, uid: uid) { return .error(e) }
        }
        Table.access { table in
            guard !Table.onDisk(index) else { return }
            if table.notify.active > 0 {
                table.moving(index, to: parent, name: name)
                if exchange, let replaced {
                    table.moving(replaced, to: table.volume[index].parent, name: table.volume[index].name)
                }
            }
            if !exchange, let replaced { table.removing(replaced, replacing: true) }
        }
        Table.edit(index, changingName: true, replacing: replaced) { volume in
            if !Table.onDisk(index), let now = FileTime.now {
                let old = volume[index].parent
                if old >= 0 { volume[old].times.touch(now) }
                if parent >= 0 { volume[parent].times.touch(now) }
                let inode = volume[index].linked ?? index
                volume[inode].times.changed = now
                if let replaced {
                    let other = volume[replaced].linked ?? replaced
                    volume[other].times.changed = now
                }
            }
            if let replaced {
                if exchange {
                    // Swap only directory entries in one table borrow. Open
                    // descriptors, descendants and attributes stay on their inodes.
                    volume[replaced].parent = volume[index].parent
                    volume[replaced].name = volume[index].name
                } else {
                    if let target = volume[replaced].linked {
                        volume[target].aliases -= 1
                        volume[replaced].linked = nil
                    }
                    volume[replaced].name.count = 0
                    volume[replaced].parent = -1
                }
            }
            volume[index].parent = parent
            volume[index].name = name
        }
        return .value(0)
    }

    static func executable(_ path: UInt64) -> Bool {
        Filesystem(console: false).canExecute(path)
    }

    func canExecute(_ path: UInt64) -> Bool {
        withExecutable(path) { _ in true } ?? false
    }

    func immutableFile(_ descriptor: UInt64) -> Bool {
        guard let entry = node(Int(Int32(truncatingIfNeeded: descriptor))) else { return false }
        #if NATIVE_DISK && !STORAGE
        // pkg reads downloaded archives using MAP_SHARED. Snapshot the
        // regular file, including any pages beyond its inline prefix.
        // installMapping(shared: true) also denies later writable mprotect.
        if case .temporary = entry { return entry.mode & 0o170000 == 0o100000 }
        #endif
        return entry.mount == 1 && entry.mode & 0o170000 == 0o100000
    }

    #if PACKAGES
    func privateFileSlot(_ number: UInt64) -> (index: Int, size: UInt64)? {
        guard number < descriptors.count, let handle = descriptors[Int(number)],
              let file = Table.file(handle.slot), file.readable, case .temporary(let i) = file.node,
              !Table.onDisk(i), file.node.mode & 0o170000 == 0o100000 else { return nil }
        return Table.withVolume { volume in
            guard volume[i].backing(i) == i else { return nil }
            return (i, UInt64(volume[i].size))
        }
    }
    #endif

    private func executableMount(_ entry: Node) -> Bool {
        #if PACKAGES
        if entry.mount == 4 { return true }
        #endif
        return entry.mount == 1
    }

    // Executable mappings of mutable package files are always private copies.
    func permitsExecution(_ descriptor: UInt64) -> Bool {
        guard let entry = node(Int(Int32(truncatingIfNeeded: descriptor))) else { return false }
        return executableMount(entry) && entry.mode & 0o170000 == 0o100000
    }

    #if PACKAGES
    func packageFile(_ number: UInt64) -> (index: Int, size: UInt64, readable: Bool, writable: Bool, volatile: Bool)? {
        guard number < descriptors.count, let handle = descriptors[Int(number)],
              let file = Table.file(handle.slot), case .temporary(let i) = file.node,
              file.node.mode & 0o170000 == 0o100000 else { return nil }
        guard !Table.access({ $0.disk.quotaFile(i) }) else { return nil }
        let writable = file.flags & 3 == 2 && !(Table.onDisk(i) && Self.dataFailed)
        #if XFCE
        guard Table.access({ $0.ensureResident(i) }) else { return nil }
        #endif
        return (Table.withVolume { $0[i].backing(i) }, UInt64(file.node.size), file.readable, writable, !Table.onDisk(i))
    }
    #endif

    #if GRAPHICS && FRAMEBUFFER
    // Recheck credentials on inherited and duplicated descriptors. A serial
    // console fd is never authorized by its terminal name or by its number.
    func framebufferMode(_ fd: UInt64, uid: UInt64) -> ResultCode? {
        guard fd < descriptors.count, let handle = descriptors[Int(fd)],
              let file = Table.file(handle.slot), file.node == .framebuffer || file.node == .video || file.node == .drm
        else { return nil }
        guard uid == 0, file.flags & 3 != 1 else { return .error(13) }
        #if arch(arm64) && XFCE && !GOP
        if file.node == .drm {
            guard file.flags & 3 == 2, KMS.owns(handle.slot) else { return .error(13) }
            return .value(6) // read/write with DRM offsets
        }
        #endif
        guard file.node == .framebuffer || Framebuffer.canMap(handle.slot) else { return .error(13) }
        return .value(UInt64(file.flags & 3))
    }
    #endif
    func withContents<T>(_ fd: UInt64, privateWriteOnly: Bool = false, readDenied: T? = nil,
                         _ body: (Span<UInt8>) -> T) -> T? {
        let index = Int(Int32(truncatingIfNeeded: fd))
        guard index >= 0, index < descriptors.count, let descriptor = descriptors[index],
              let file = Table.file(descriptor.slot), file.fifo == nil else { return nil }
        // vn_mmap checks FREAD only for explicit PROT_READ. A private
        // PROT_WRITE mapping does not modify the vnode.
        guard file.readable || (privateWriteOnly && file.flags & 3 == 1 &&
            file.node.mode & 0o170000 == 0o100000) else { return readDenied }
        #if PACKAGES && XFCE
        // A quarterly dependency often installs precisely the library
        // already bundled for Xfce. For private mappings only, let the VM
        // share immutable image pages after a byte-for-byte comparison.
        // Recheck each time so in-place changes and upgrades stay visible.
        if case .temporary(let i) = file.node, let base = Table.withVolume({ volume -> Int? in
            let entry = volume[i]
            guard entry.parent <= -7, entry.size >= 4096, entry.name.count != 0 else { return nil }
            return BaseImage.lookup(-7 - entry.parent, entry.name.bytes.span.extracting(0..<entry.name.count))
        }) {
            return file.node.contents { bytes in
                if let result = BaseImage.contents(base, { original -> T in
                    if original.count != bytes.count { return body(bytes) }
                    for j in 0..<bytes.count where bytes[j] != original[j] { return body(bytes) }
                    return body(original)
                }) { return result }
                return body(bytes)
            }
        }
        #endif
        return file.node.contents(body)
    }

    enum ExecutableResult<Value> {
        case value(Value)
        case error(UInt64)
    }

    // Keep pathname errors distinct from failures after entering the image
    // loader. Follow FreeBSD exec_check_permissions before exposing bytes.
    func executableResult<T>(_ path: UInt64, uid: UInt64 = 0,
                             identified: (ExecutableFile) -> Void = { _ in },
                             resolved: (Span<UInt8>, Span<UInt8>) -> Void = { _, _ in },
                             _ body: (Span<UInt8>) -> T) -> ExecutableResult<T> {
        let entry: Node
        var parent = Directory.root
        var name = TemporaryFile.Name()
        let result = UserSpace.string(path, limit: 1024, tooLong: Lookup.error(63)) { source in
            resolve(source, uid: uid, leaf: { dir, component in
                parent = dir
                name = TemporaryFile.Name(component)
            })
        }
        switch result ?? .error(14) {
        case .missing: return .error(2) // ENOENT
        case .error(let error): return .error(error)
        case .found(let node): entry = node
        }
        if let error = executionError(entry, uid: uid) { return .error(error) }
        guard let file = entry.executableFile else { return .error(13) }
        identified(file)
        // Resolve before borrowing the image contents. A package path can
        // itself traverse the file table containing the executable.
        if name.count > 0 {
            _ = directoryPath(parent) { prefix in
                resolved(prefix, name.bytes.span.extracting(0..<name.count))
                return .value(0)
            }
        }
        guard let value = entry.contents(body) else { return .error(5) }
        return .value(value)
    }

    // Resolve before borrowing a main executable's contents. Only immutable
    // files can be pinned this way. A missing interpreter matters only when
    // the program requests it, so static fexecve still works after chroot.
    struct Interpreter {
        private let source: ExecutableResult<Node>

        var file: ExecutableFile? {
            if case .value(let node) = source { return node.executableFile }
            return nil
        }

        init(_ name: Span<UInt8>, in fs: borrowing Filesystem, uid: UInt64) {
            switch fs.resolve(name, uid: uid) {
            case .error(let error): source = .error(error)
            case .missing: source = .error(2)
            case .found(let node):
                if let error = fs.executionError(node, uid: uid) { source = .error(error) }
                else if node.mount != 1 { source = .error(13) }
                else { source = .value(node) }
            }
        }

        func contents<T>(_ body: (Span<UInt8>) -> T) -> ExecutableResult<T> {
            switch source {
            case .error(let error): return .error(error)
            case .value(let node):
                guard let value = node.contents(body) else { return .error(5) }
                return .value(value)
            }
        }
    }

    private func executionError(_ entry: Node, uid: UInt64) -> UInt64? {
        let mode = entry.mode
        guard executableMount(entry), mode & 0o170000 == 0o100000, mode & 0o111 != 0 else {
            return 13 // EACCES, including noexec and non-regular files
        }
        guard entry.size != 0 else { return 8 } // ENOEXEC
        if let error = entry.access(1, uid: uid, groups: groups) { return error }
        #if NATIVE_DISK
        if case .base(let i) = entry, NativeFiles.owns(i) {
            return Table.access { table in
                for slot in 0..<table.files.count {
                    if let file = table.files[slot], file.node == entry && file.flags & 3 != 0 { return 26 }
                }
                return nil
            }
        }
        #endif
        #if PACKAGES
        if case .temporary(let i) = entry {
            // Closing a writable descriptor need not release the shared
            // mapping, and a dup or inherited descriptor can keep it open.
            return Table.access { table in
                for slot in 0..<table.files.count {
                    if let file = table.files[slot], file.node == entry && file.flags & 3 != 0 { return 26 }
                }
                return table.volume[i].pinned(i, writersOnly: true) ? 26 : nil
            }
        }
        #endif
        return nil
    }

    // fexecve checks current credentials against the pinned vnode. Neither
    // the file offset nor a subsequent change to a symlink affects it.
    func descriptorExecutable<T>(_ descriptor: UInt64, uid: UInt64,
                                 identified: (ExecutableFile) -> Void = { _ in },
                                 _ body: (Span<UInt8>, Span<UInt8>) -> T) -> ExecutableResult<T> {
        let fd = Int(Int32(truncatingIfNeeded: descriptor))
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
              let file = Table.file(handle.slot), file.flags & 3 == 0 else { return .error(9) }
        let entry = file.node
        if entry.mount == 5 { return .error(22) }
        if let error = executionError(entry, uid: uid) { return .error(error) }
        guard let file = entry.executableFile else { return .error(13) }
        identified(file)
        let result: T?
        switch entry {
        case .base(let index):
            result = BaseImage.path(index) { path in
                visiblePath(path) { name in entry.contents { body(name, $0) } }
            } ?? nil
        case .world(let index, _):
            result = World.withEntry(index) { path, bytes in visiblePath(path) { body($0, bytes) } }
        case .binary:
            // Multiple rescue aliases share a single immutable vnode.
            result = entry.contents { body(Span(), $0) }
        default: return .error(13)
        }
        guard let result else { return .error(5) }
        return .value(result)
    }

    func withExecutable<T>(_ path: UInt64, uid: UInt64 = 0, _ body: (Span<UInt8>) -> T) -> T? {
        guard case .value(let value) = executableResult(path, uid: uid, body) else { return nil }
        return value
    }

    private func flock(_ fd: Int, _ how: UInt64) -> ResultCode {
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
              let file = Table.file(handle.slot) else { return .error(9) }
        guard !file.pathOnly, let request = AdvisoryLock(file.node, exclusive: how & 2 != 0) else { return .error(45) }
        let slot = handle.slot
        return Table.access { table in
            // sys_flock gives LOCK_UN precedence, then LOCK_EX, then LOCK_SH.
            if how & 8 != 0 {
                table.files[slot]?.lock = nil
                return .value(0)
            }
            guard how & 3 != 0 else { return .error(9) }
            if table.conflicts(request, except: slot) {
                // FreeBSD lf_setlock drops a shared lock only when sleeping
                // for an upgrade. A failed LOCK_NB preserves the old lock.
                if request.exclusive && how & 4 == 0 { table.files[slot]?.lock = nil }
                return .error(35)
            }
            table.files[slot]?.lock = request
            return .value(0)
        }
    }

    private enum OpenSource {
        case path(UInt64, Int)
        case handle(UInt64)
    }

    static func cancelFIFO(_ slot: Int) { Table.release(slot) }
    static func fifoConnected(_ slot: Int) -> Bool { Table.file(slot)?.fifo?.connected == true }

    // Retain the open description across a blocking transfer, even if
    // another thread closes and reuses its descriptor before wakeup.
    private mutating func transferFIFO(_ fifo: Pipes.FIFO, _ slot: Int, _ flags: UInt32,
                                       _ r: UserFrame, mayYield: Bool) -> ResultCode {
        let reading = r.x8 == 3 || r.x8 == 120
        guard reading ? fifo.mode != 1 : fifo.mode != 0 else { return .error(9) }
        let result: ResultCode
        switch r.x8 {
        case 3: result = Pipes.read(fifo.input, r.x1, r.x2)
        case 4: result = Pipes.write(fifo.output, r.x1, r.x2)
        case 120:
            result = Self.vectors(r, start: 0) { address, length, _ in
                Pipes.read(fifo.input, address, length)
            }
        case 121: result = Pipes.writev(fifo.output, r.x1, r.x2)
        default: return .error(22)
        }
        if case .error(35) = result, mayYield, flags & 4 == 0 {
            if waitingFIFO == nil { Table.retain(slot); waitingFIFO = slot }
        } else if waitingFIFO != nil {
            waitingFIFO = nil
            Table.release(slot)
        }
        return result
    }

    private mutating func finishFIFO(_ slot: Int, flags: UInt32) -> ResultCode {
        guard let file = Table.file(slot), let fifo = file.fifo else { return .error(9) }
        guard flags & 4 != 0 || fifo.connected else { return .error(35) }
        waitingFIFO = nil
        for fd in 0..<descriptorLimit where descriptors[fd] == nil {
            descriptors[fd] = Descriptor(slot: slot, closeOnExec: flags & Self.closeOnExec != 0,
                                         closeOnFork: flags & Self.closeOnFork != 0)
            if let i = file.node.watchIndex { Table.access { $0.report(i, Inotify.open) } }
            return .value(UInt64(fd))
        }
        Self.cancelFIFO(slot)
        return .error(24)
    }

    private mutating func open(_ source: OpenSource, flags: UInt32, mode: UInt64,
                               uid: UInt64, mayYield: Bool = false) -> ResultCode {
        // Retry against the held inode. The original name may now refer
        // to a different FIFO, or the caller may have unmapped its string.
        if let slot = waitingFIFO { return finishFIFO(slot, flags: flags) }
        if case .handle = source {
            guard uid == 0 else { return .error(1) }
            guard flags & 0x0080_0200 == 0 else { return .error(22) } // O_CREAT or path lookup flags
        }
        // O_NONBLOCK, O_NOFOLLOW, O_CREAT, O_TRUNC, O_EXCL, O_APPEND,
        // O_NOCTTY, O_DIRECTORY, O_CLOEXEC, O_VERIFY, O_SHLOCK and O_EXLOCK.
        // FreeBSD cp -R confines every destination open to the original
        // dirfd. O_RESOLVE_BENEATH applies to lookup, not the open file.
        let pathOnly = flags & Self.pathFlag != 0
        let allowEmpty = flags & Self.emptyPath != 0
        // Only the access mode is ignored. O_EXEC still requires VEXEC.
        let flags = pathOnly ? flags & ~3 : flags
        guard flags & 3 != 3, flags & ~(0x08b6_8f3f | Self.syncFlags | Self.pathFlag | Self.emptyPath) == 0,
              !allowEmpty || flags & 0x200 == 0 else { return .error(22) }
        let search = flags & 0x40000 != 0
        // O_DIRECTORY is independent. On a regular file O_SEARCH
        // requests O_EXEC, including on a newly created file.
        if search && flags & 3 != 0 { return .error(22) }
        if flags & 0x20a00 == 0x20a00 { return .error(22) } // O_DIRECTORY | O_CREAT | O_EXCL
        var free: Int?
        for i in 0..<descriptorLimit where descriptors[i] == nil { free = i; break }
        guard let target = free else { return .error(24) }
        guard let slot = Table.available() else { return .error(23) }
        let entry: Node
        let resolved: Lookup
        switch source {
        case .path(let path, let fd):
            let follow = flags & 0x100 == 0 && flags & 0xa00 != 0xa00
            var sourceFD: Int?
            resolved = UserSpace.string(path, limit: 1024, tooLong: Lookup.error(63)) { name in
                resolve(name, at: fd, allowEmpty: allowEmpty, uid: uid, follow: follow,
                        beneath: flags & 0x0080_0000 != 0,
                        alias: { sourceFD = $0; return true })
            } ?? .error(14)
            if let sourceFD {
                guard let handle = descriptors[sourceFD], let original = Table.file(handle.slot),
                      flags & ~(3 | Self.closeOnExec | Self.closeOnFork) == 0,
                      original.flags & 3 == 2 || original.flags & 3 == flags & 3 else { return .error(13) }
                if case .memoryDevice = original.node, uid != 0 { return .error(13) }
                return duplicate(sourceFD, 0, fixed: false, cloexec: flags & Self.closeOnExec != 0,
                                 clofork: flags & Self.closeOnFork != 0)
            }
        case .handle(let address):
            resolved = handleLookup(address, uid: uid)
        }
        switch resolved {
        case .error(let e): return .error(e)
        case .missing(let dir, let name, let whiteout):
            guard flags & 0x200 != 0 else { return .error(2) }
            guard flags & 0x20000 == 0 else { return .error(20) }
            switch create(in: dir, name: name, mode: mode, uid: uid, directory: false,
                          replacing: whiteout, regular: true) {
            case .found(let item): entry = item
            case .error(let e): return .error(e)
            default: return .error(2)
            }
        case .found(let node):
            if flags & 0xa00 == 0xa00 { return .error(17) }
            #if NETWORK && LOCAL_SOCKETS
            if !pathOnly && node.mode & 0o170000 == 0o140000 { return .error(45) }
            #endif
            if node.isSymlink && (!pathOnly || search) { return .error(31) } // O_NOFOLLOW
            if flags & 0x20000 != 0 && node.directory == nil { return .error(20) }
            // Empty lookups may return pipe and socket descriptions that
            // are not filesystem nodes and cannot be reopened as vnodes.
            if allowEmpty && node.mount == 5 { return .error(20) }
            // A PTY slot can be recycled after hangup. A path-only open
            // must not pin the live endpoint or reopen its successor.
            if case .pty = node, pathOnly || allowEmpty { return .error(45) }
            let requested: UInt64 = pathOnly ? (search ? 1 : 0)
                : (search ? 1 : (flags & 3 == 1 ? 0 : 4)) | (flags & 0x403 != 0 ? 2 : 0)
            if node.directory != nil && requested & 2 != 0 { return .error(21) }
            if let e = node.access(requested, uid: uid, groups: groups, checkText: true) { return .error(e) }
            // This provider belongs to the pager. Never expose its raw
            // backing or permit ordinary reads/writes of other tasks' data.
            #if NATIVE_DISK && !XFCE && hasFeature(Embedded)
            if case .usbDisk = node {
                guard uid == 0, root == .root, firstRoot == nil else { return .error(13) }
            }
            #endif
            if node == .memoryDisk { return .error(16) }
            // firstRoot also records a jail attached at the host root.
            if case .memoryDevice = node {
                guard uid == 0, root == .root, firstRoot == nil, !pathOnly,
                      flags & ~(Self.closeOnExec | Self.closeOnFork) == 0 else { return .error(13) }
            }
            if pathOnly {
                entry = node
            } else if node == .tty, let pty {
                guard Pseudoterminal.active(pty) else { return .error(6) }
                entry = .pty(pty.index, master: false)
                if let e = entry.access(requested, uid: uid, groups: groups) { return .error(e) }
            } else {
                if node == .tty && controllingTTY == nil { return .error(6) }
                entry = node == .tty ? .console : node
            }
        }
        if pathOnly {
            // path_fileops retains vnode identity for *at, fstat and
            // fexecve. There is no VOP_OPEN or advisory lock acquisition.
            if let i = entry.watchIndex { Table.access { $0.report(i, Inotify.open) } }
            // vn_open clears O_TRUNC after creating a fresh vnode.
            if flags & 0x400 != 0, case .found = resolved { return .error(22) }
            let type = entry.mode & 0o170000
            let events = (type == 0o100000 || type == 0o040000) &&
                entry.access(4, uid: uid, groups: groups) == nil
            install(entry, flags: flags, at: target, slot: slot, chargeUID: uid, pathEvents: events)
            return .value(UInt64(target))
        }
        // Open holds the CPU until install. Test the lock before O_TRUNC
        // so a failed acquisition neither changes the file nor leaks an fd.
        var lock: AdvisoryLock?
        if flags & 0x30 != 0 {
            guard let request = AdvisoryLock(entry, exclusive: flags & 0x20 != 0) else { return .error(45) }
            if Table.access({ $0.conflicts(request, except: slot) }) { return .error(35) }
            lock = request
        }
        if case .temporary(let i) = entry {
            let special = Table.withVolume { $0[i].special }
            if case .device = special { return .error(45) }
            if !search, case .fifo(let existing, _) = special {
                switch Pipes.FIFO.open(existing, flags: flags) {
                case .error(let error): return .error(error)
                case .opened(let fifo):
                    Table.access { table in
                        table.volume[i].opens += 1
                        if existing == nil {
                            table.volume[i].special = .fifo(fifo.input, owner: UInt32(truncatingIfNeeded: uid))
                        }
                        table.files[slot] = File(node: entry, flags: flags & 15,
                                                 descriptionID: table.freshDescriptionID(), fifo: fifo, lock: lock)
                        table.notify.wake = true
                    }
                    if flags & 4 == 0 && !fifo.connected {
                        if mayYield { waitingFIFO = slot }
                        else { Self.cancelFIFO(slot) }
                        return .error(35)
                    }
                    return finishFIFO(slot, flags: flags)
                }
            }
            if flags & 0x400 != 0, case .error(let e) = Table.resize(i, 0) { return .error(e) }
        }
        #if NATIVE_DISK
        if flags & 0x400 != 0, case .base(let i) = entry, NativeFiles.owns(i),
           entry.size != 0, !NativeFiles.truncate(i, size: 0) { return .error(5) }
        #endif
        #if STORAGE
        // A failed create or truncate must not consume a descriptor.
        guard Table.access({ $0.commitPending() }) else { return .error(5) }
        #endif
        #if GRAPHICS && FRAMEBUFFER
        if entry == .mouse && !Framebuffer.mouseOpen(slot) { return .error(16) }
        #if arch(arm64) && XFCE && !GOP
        if entry == .devctl && !DisplayEvents.open(slot) { return .error(16) }
        #endif
        #endif
        if case .pty(let i, false) = entry {
            guard Pseudoterminal.withPair(i, { $0.openSlave() }) else { return .error(6) }
        }
        install(entry, flags: flags, at: target, slot: slot, lock: lock, chargeUID: uid)
        #if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
        if entry == .drm && flags & 3 == 2 { KMS.open(slot) }
        #endif
        if let i = entry.watchIndex { Table.access { $0.report(i, Inotify.open) } }
        return .value(UInt64(target))
    }

    private static func writeBytes(_ node: Node, _ address: UInt64, _ count: UInt64,
                                   _ position: Int, uid: UInt64, limit: inout FileSizeLimit,
                                   first: Bool) -> ResultCode {
        if case .shm(let i) = node {
            return PosixSHM.access { $0.transfer(i, at: position, address: address, count: count, writing: true) }
        }
        #if NATIVE_DISK
        if case .base(let i) = node, NativeFiles.owns(i) {
            if count == 0 { return .value(0) }
            guard count <= Int.max, position >= 0 else { return .error(22) }
            let offset = UInt64(position)
            if !first && offset >= limit.bytes { return .value(0) }
            guard limit.permits(offset + 1) else { return .error(27) }
            let length = min(count, limit.bytes - offset)
            return UserSpace.read(address, length) { bytes in
                guard let n = NativeFiles.write(i, offset: offset, from: bytes) else { return .error(5) }
                return .value(UInt64(n))
            } ?? .error(14)
        }
        #endif
        guard case .temporary(let index) = node else { return .error(9) }
        if count == 0 { return .value(0) }
        guard count <= Int.max else { return .error(22) }
        let capacity = Table.capacity(index)
        guard position < capacity else { return .error(27) }
        // At an iovec boundary, earlier vectors may already have filled
        // the allowance. Return the partial write without signaling.
        if !first && UInt64(position) >= limit.bytes { return .value(0) }
        guard limit.permits(UInt64(position) + 1) else { return .error(27) }
        let length = min(count, min(UInt64(capacity - position), limit.bytes - UInt64(position)))
        return UserSpace.read(address, length) { data in
            Table.write(index, data, at: position, uid: uid)
        } ?? .error(14)
    }

    #if hasFeature(Embedded)
    #if NATIVE_DISK && !MAC_BIBA
    func concurrentNative(_ r: UserFrame, cpu: Int, vm: Int) -> ResultCode? {
        guard fileGroup == 0, r.x0 < descriptors.count,
              let handle = descriptors[Int(r.x0)] else { return nil }
        if r.x8 == 95 || r.x8 == 550 || r.x8 == 551 || r.x8 == 478 {
            let claimed: (File, UInt64)? = SMP.metadata {
                guard let file = Table.file(handle.slot), case .base(let i) = file.node,
                      !file.pathOnly, file.fifo == nil, let info = NativeFiles.stat(i),
                      info.mode & 0o170000 == 0o100000, info.size <= Int.max,
                      file.nativeIncarnation != 0, file.nativeIncarnation == NativeFiles.incarnation(i),
                      !PosixSHM.access({ $0.hasNative(info.inode) }), VirtioBlock.independentRoot,
                      SMP.claim(.native(info.inode), cpu: cpu) else { return nil }
                return (file, info.inode)
            }
            guard let (file, inode) = claimed else { return nil }
            defer { SMP.metadata { SMP.release(.native(inode), cpu: cpu) } }
            if r.x8 == 95 || r.x8 == 550 {
                return NativeFiles.sync(cpu, inode: inode) ? .value(0) : .error(5)
            }
            guard NativeFiles.drain(cpu) else { return .error(5) }
            if r.x8 == 551 {
                let fields = SMP.metadata { file.node.statFields() }
                return UserSpace.residentOutput(vm, r.x1, 224) { fields.encode(into: &$0) } ? .value(0) : nil
            }
            return SMP.metadata {
                guard r.x2 <= 2, let next = Self.seekOffset(file, r) else { return nil }
                Table.access { $0.files[handle.slot]!.offset = next }
                return .value(UInt64(next))
            }
        }
        guard r.x8 == 3 || r.x8 == 4 || r.x8 == 475 || r.x8 == 476,
              r.x2 > 0, r.x2 <= 131072 else { return nil }
        let writing = r.x8 == 4 || r.x8 == 476
        let positioned = r.x8 >= 475
        if positioned && r.x3 > Int.max { return nil }
        let slot = handle.slot
        var synchronous = false
        let t: NativeFiles.Transfer? = SMP.metadata {
            Table.access { table in
                guard let file = table.files[slot], case .base(let i) = file.node,
                      table.notify.active == 0, !file.pathOnly, file.fifo == nil,
                      writing ? file.flags & 3 != 0 : file.readable
                else { return nil }
                let offset: Int
                if writing && file.flags & 8 != 0 {
                    guard let size = NativeFiles.logicalSize(i, cpu: cpu), size <= Int.max else { return nil }
                    offset = Int(size)
                } else { offset = positioned ? Int(r.x3) : file.offset }
                guard offset >= 0, !writing || UInt64(offset) + r.x2 <= fileSize.bytes else { return nil }
                synchronous = file.flags & Self.syncFlags != 0
                return NativeFiles.claim(i, incarnation: file.nativeIncarnation, cpu: cpu,
                                         position: offset, length: Int(r.x2), writing: writing)
            }
        }
        guard let t else { return nil }
        let result = NativeFiles.transfer(t, cpu: cpu, vm: vm, address: r.x1, writing: writing,
                                          synchronous: synchronous)
        SMP.metadata {
            if !positioned, case .value(let n) = result {
                Table.access { $0.files[slot]!.offset = Int(t.offset + n) }
            }
            SMP.release(.native(t.number), cpu: cpu)
        }
        return result
    }
    #endif

    private struct Transfer {
        let inode, offset, payload, count: Int
    }

    private func concurrentMetadata(_ r: UserFrame, cpu: Int, vm: Int, handle: Descriptor) -> UInt64? {
        let slot = handle.slot
        if r.x8 == 551 {
            let fields: Node.StatFields? = SMP.metadata {
                guard let file = Table.file(slot), case .temporary(let i) = file.node,
                      !Table.onDisk(i), file.fifo == nil, SMP.claim(.inode(i), cpu: cpu) else { return nil }
                defer { SMP.release(.inode(i), cpu: cpu) }
                #if MAC_BIBA
                guard file.node.biba.dominates(groups.biba.effective) else { return nil }
                #endif
                return file.node.statFields()
            }
            guard let fields else { return nil }
            return UserSpace.residentOutput(vm, r.x1, 224) { fields.encode(into: &$0) } ? 0 : nil
        }
        return SMP.metadata {
            guard let file = Table.file(slot), case .temporary(let i) = file.node,
                  !Table.onDisk(i), !file.pathOnly, file.fifo == nil else { return nil }
            if r.x8 == 92 {
                if r.x1 == 1 { return (handle.closeOnExec ? 1 : 0) | (handle.closeOnFork ? 4 : 0) }
                return r.x1 == 3 ? UInt64(file.flags) : nil
            }
            guard r.x8 == 478, r.x2 <= 2, SMP.claim(.inode(i), cpu: cpu) else { return nil }
            defer { SMP.release(.inode(i), cpu: cpu) }
            guard let next = Self.seekOffset(file, r) else { return nil }
            Table.access { $0.files[slot]!.offset = next }
            return UInt64(next)
        }
    }

    // The directory read grant keeps the descriptor and open description
    // alive. Resolve the actual flags and offset at entry, including dup and
    // fork aliases. Contention or a possible fault goes to ordinary dispatch
    // with no changes to file state or user memory.
    func concurrentIO(_ r: UserFrame, cpu: Int, vm: Int, allowChannels: Bool) -> UInt64? {
        #if STORAGE && !PACKAGES
        return nil
        #else
        guard r.x0 < descriptors.count, let descriptor = descriptors[Int(r.x0)], fileGroup == 0 else { return nil }
        if r.x8 == 478 || r.x8 == 551 || r.x8 == 92 {
            return concurrentMetadata(r, cpu: cpu, vm: vm, handle: descriptor)
        }
        guard r.x2 > 0 && r.x2 <= Int.max else { return nil }
        let slot = descriptor.slot
        let writing = r.x8 == 4 || r.x8 == 476
        let positioned = r.x8 == 475 || r.x8 == 476
        var channel: Int?
        let transfer: Transfer? = SMP.metadata {
            Table.access { table -> Transfer? in
                guard let file = table.files[slot], file.fifo == nil, !file.pathOnly,
                      writing ? file.flags & 3 != 0 : file.readable else { return nil }
                if case .channel(let i, _, _) = file.node {
                    if allowChannels && !positioned && SMP.claim(.pair(i >> 1), cpu: cpu) {
                        channel = i
                    }
                    return nil
                }
                guard case .temporary(let i) = file.node, !Table.onDisk(i),
                      table.notify.active == 0, !table.volume[i].isDirectory else { return nil }
                #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                guard table.volume[i].fatEntry == nil else { return nil }
                #endif
                let size = table.volume[i].size
                guard size <= Table.volatileCapacity, !positioned || r.x3 <= Int.max else { return nil }
                #if PACKAGES
                #if XFCE
                guard i < DataVolume.inlineEnd && !table.volume[i].largeTemporary else { return nil }
                #endif
                guard !table.volume[i].pinned(i), table.volume[i].backing(i) == i else { return nil }
                #endif
                let start = writing && file.flags & 8 != 0 ? size : positioned ? Int(r.x3) : file.offset
                guard start >= 0 && start <= size else { return nil }
                let count = writing ? Int(r.x2) : min(Int(r.x2), size - start)
                guard count > 0 && count <= Table.volatileCapacity - start else { return nil }
                if writing {
                    guard UInt64(start + count) <= fileSize.bytes else { return nil }
                    #if PACKAGES
                    // Growth may change extent placement or quota accounting.
                    guard start + count <= size else { return nil }
                    #endif
                }
                guard SMP.claim(.inode(i), cpu: cpu) else { return nil }
                return Transfer(inode: i, offset: start, payload: table.payloadOffset(i) + start, count: count)
            }
        }
        if let channel {
            defer { SMP.metadata { SMP.release(.pair(channel >> 1), cpu: cpu) } }
            return Pipes.transfer(channel, vm: vm, writing: writing, address: r.x1, count: Int(r.x2))
        }
        guard let t = transfer else { return nil }
        #if SINGLE_USER && !MULTIUSER
        let begin = clock_ticks()
        #endif
        let copied = UserSpace.transferResident(vm: vm, address: r.x1, payload: t.payload,
                                                count: t.count, writingFile: writing)
        #if SINGLE_USER && !MULTIUSER
        let end = clock_ticks()
        #endif
        return SMP.metadata {
            defer { SMP.release(.inode(t.inode), cpu: cpu) }
            guard copied else { return nil }
            Table.access { table in
                if !positioned { table.files[slot]!.offset = t.offset + t.count }
                if writing {
                    table.volume[t.inode].size = max(table.volume[t.inode].size, t.offset + t.count)
                    table.modified(t.inode)
                } else if let now = FileTime.now {
                    table.volume[t.inode].times.access = now
                }
            }
            #if SINGLE_USER && !MULTIUSER
            SMP.observeIO(cpu, inode: t.inode, begin: begin, end: end)
            #endif
            return UInt64(t.count)
        }
        #endif
    }
    #endif

    // Pin an open description rather than a descriptor number. LIO_NOP
    // and aio_cancel only need to check whether a descriptor exists.
    func retainAIO(_ fd: Int, operation: UInt32) -> ResultCode {
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
              let file = Table.file(handle.slot) else { return .error(9) }
        if operation == 0 { return .value(0) }
        if file.pathOnly { return .error(9) }
        let required: UInt64 = operation & 8 != 0 ? 0x100 : (operation & 1 != 0 ? 14 : 13)
        guard handle.capability.allows(required) else { return .error(93) }
        if operation & 1 != 0 && file.flags & 3 == 0 { return .error(9) }
        if operation & 2 != 0 && !file.readable { return .error(9) }
        guard !file.stream, file.node.mode & 0o170000 == 0o100000 else { return .error(45) }
        Table.retain(handle.slot)
        return .value(UInt64(handle.slot))
    }

    static func releaseAIO(_ slot: Int) { Table.release(slot) }

    // lio_listio is the one syscall that can submit two independent AIO
    // writes before the scheduler services the queue. Keep all fd, user VM
    // and native filesystem access on the BSP. A rejected pair has made no
    // disk change and the caller runs the two ordinary AIO jobs in order.
    static func performAIOPair(_ left: borrowing AsyncIO.Request,
                               _ right: borrowing AsyncIO.Request)
        -> (ResultCode, ResultCode)? {
        #if NATIVE_DISK
        guard left.operation == 1, right.operation == 1,
              left.slot >= 0, right.slot >= 0, left.count == 1, right.count == 1,
              left.vectors[0].length == 512, right.vectors[0].length == 512,
              left.offset % 512 == 0, right.offset % 512 == 0,
              left.offset <= UInt64(Int.max) - 512,
              right.offset <= UInt64(Int.max) - 512,
              let first = Table.file(left.slot), let second = Table.file(right.slot),
              first.flags & 8 == 0, second.flags & 8 == 0,
              case .base(let firstIndex) = first.node,
              case .base(let secondIndex) = second.node,
              NativeFiles.owns(firstIndex), NativeFiles.owns(secondIndex)
        else { return nil }
        var firstBytes = InlineArray<512, UInt8>(repeating: 0)
        var secondBytes = InlineArray<512, UInt8>(repeating: 0)
        guard UserSpace.read(left.vectors[0].address, 512, { source in
                  for i in 0..<512 { firstBytes[i] = source[i] }
                  return true
              }) == true,
              UserSpace.read(right.vectors[0].address, 512, { source in
                  for i in 0..<512 { secondBytes[i] = source[i] }
                  return true
              }) == true else { return nil }
        switch NativeFiles.writeExistingSectorPair(firstIndex, at: left.offset,
                                                   from: firstBytes.span, secondIndex,
                                                   at: right.offset, from: secondBytes.span) {
        case .unavailable: return nil
        case .committed: return (.value(512), .value(512))
        case .failed: return (.error(5), .error(5))
        }
        #else
        return nil
        #endif
    }

    static func performAIO(_ job: borrowing AsyncIO.Request) -> ResultCode {
        // FreeBSD aio_process_rw uses the AIO daemon's limits.
        var limit = FileSizeLimit()
        let slot = job.slot
        guard var file = Table.file(slot) else { return .error(9) }
        if job.operation & 8 != 0 { // LIO_SYNC or LIO_DSYNC
            #if STORAGE
            if file.node.mount == 4 && !sync() { return .error(5) }
            #endif
            return .value(0)
        }
        let writing = job.operation & 1 != 0
        let shared = job.operation & 0x40 != 0
        if !shared { file.offset = Int(job.offset) }
        if writing && file.flags & 8 != 0 { file.offset = Int(file.node.size) }
        var total: UInt64 = 0
        var error: UInt64?
        for i in 0..<job.count where job.vectors[i].length != 0 {
            let v = job.vectors[i]
            let result: ResultCode
            if writing {
                result = writeBytes(file.node, v.address, v.length, file.offset, uid: UInt64(file.chargeUID),
                                    limit: &limit, first: total == 0)
            } else {
                result = read(file, into: v.address, count: v.length)
            }
            if case .error(let e) = result { error = e; break }
            if case .value(let n) = result {
                total += n
                file.offset += Int(n)
                if n < v.length { break }
            }
        }
        #if STORAGE
        guard Table.access({ $0.commitPending() }) else { return .error(5) }
        #endif
        if shared && total > 0 { Table.access { $0.files[slot]?.offset = file.offset } }
        if let error { return .error(error) }
        return .value(total)
    }

    private static func seekOffset(_ file: File, _ r: UserFrame) -> Int? {
        let start = r.x2 == 0 ? 0 : r.x2 == 1 ? file.offset : Int(file.node.size)
        let (next, overflow) = start.addingReportingOverflow(Int(truncatingIfNeeded: r.x1))
        return !overflow && next >= 0 ? next : nil
    }

    private static func write(_ file: File, _ r: UserFrame, limit: inout FileSizeLimit) -> (ResultCode, Int) {
        // FreeBSD vn_write applies IO_APPEND even to pwrite[v]. A
        // positioned write still leaves the open description offset alone.
        let start = file.flags & 8 != 0 ? Int(file.node.size) : file.offset
        func transfer(_ address: UInt64, _ count: UInt64, _ position: Int) -> ResultCode {
            writeBytes(file.node, address, count, position, uid: UInt64(file.chargeUID),
                       limit: &limit, first: position == start)
        }
        let result = r.x8 == 121 || r.x8 == 290
            ? vectors(r, start: start, transfer) : transfer(r.x1, r.x2, start)
        if case .value(let n) = result, n > 0 { return (result, start + Int(n)) }
        return (result, file.offset)
    }

    // Accept supplemental bytes from root but never count them as entropy.
    // Every output word still requires a fresh successful hardware read.
    private static func feedRandom(_ address: UInt64, _ count: UInt64, _ position: Int) -> ResultCode {
        if count == 0 { return .value(0) }
        guard count <= Int.max else { return .error(22) }
        return UserSpace.read(address, count) { bytes in
            Table.access { table in
                var input = table.randomInput
                for i in 0..<bytes.count { input = ((input << 7) | (input >> 57)) ^ UInt64(bytes[i]) }
                table.randomInput = input
            }
            return ResultCode.value(count)
        } ?? .error(14)
    }

    private static func readDevice(_ node: Node, _ address: UInt64, _ count: UInt64) -> ResultCode {
        guard count <= Int.max else { return .error(22) }
        if count == 0 || node == .null { return .value(0) }
        if node == .zero {
            return UserSpace.write(address, count) { $0.update(repeating: 0) } ? .value(count) : .error(14)
        }
        // The same hardware source as getrandom(2). A zero word signals
        // failure. Never substitute predictable bytes for unavailable data.
        // Match an LP64 MAXPHYS transfer. Bound device work per turn
        // while allowing a full large read without 256 extra syscalls.
        let length = min(count, 1 << 20)
        var written: UInt64 = 0
        let ok = UserSpace.write(address, length) { data in
            var bits: UInt64 = 0
            for i in 0..<data.count {
                if i & 7 == 0 {
                    bits = cpu_random()
                    if bits == 0 { return }
                    bits ^= Table.access { table in
                        let input = table.randomInput
                        table.randomInput = 0
                        return input
                    }
                }
                data[i] = UInt8(truncatingIfNeeded: bits)
                bits >>= 8
                written += 1
            }
        }
        if !ok { return .error(14) }
        return written == 0 ? .error(5) : .value(written)
    }

    private static func read(_ file: File, into address: UInt64, count: UInt64) -> ResultCode {
        #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
        if let i = file.node.temporaryIndex, Table.access({ table in
            if let k = table.fatIndex(i) { return !table.ready(k) }
            return false
        }) { return .error(6) }
        #endif
        guard file.node.directory == nil else { return .error(21) }
        if case .shm(let i) = file.node {
            return PosixSHM.access { $0.transfer(i, at: file.offset, address: address, count: count, writing: false) }
        }
        guard count <= Int.max else { return .error(22) }
        #if NATIVE_DISK
        if case .base(let i) = file.node, NativeFiles.owns(i) {
            let n = min(Int(count), max(0, Int(file.node.size) - file.offset))
            if n == 0 { return .value(0) }
            var result: Int?
            guard UserSpace.write(address, UInt64(n), { output in
                result = NativeFiles.read(i, offset: UInt64(file.offset), into: &output)
            }) else { return .error(14) }
            guard let result else { return .error(5) }
            return .value(UInt64(result))
        }
        #endif
        func copy(_ source: Span<UInt8>) -> ResultCode {
            let n = min(Int(count), max(0, source.count - file.offset))
            if n == 0 { return .value(0) }
            return UserSpace.write(address, UInt64(n)) { output in
                #if hasFeature(Embedded)
                UserSpace.copy(source.extracting(file.offset..<(file.offset + n)), into: &output)
                #else
                for i in 0..<n { output[i] = source[file.offset + i] }
                #endif
            } ? .value(UInt64(n)) : .error(14)
        }
        let result: ResultCode
        #if NATIVE_DISK && !STORAGE
        if case .temporary(let i) = file.node, file.node.size > Table.volatileCapacity {
            let n = min(Int(count), max(0, Int(file.node.size) - file.offset))
            if n == 0 { return .value(0) }
            var ok = false
            guard UserSpace.write(address, UInt64(n), { output in
                ok = Table.access { $0.copyTemporary(i, at: file.offset, into: &output) }
            }) else { return .error(14) }
            result = ok ? .value(UInt64(n)) : .error(5)
        } else { result = file.node.contents(copy) ?? .error(9) }
        #elseif PACKAGES && XFCE
        if case .temporary(let i) = file.node, let direct = Table.access({ table -> ResultCode? in
            let size = table.volume[i].size
            guard table.volume[i].extent < 0 && table.direct(i, size) else { return nil }
            let n = min(Int(count), max(0, size - file.offset))
            if n == 0 { return .value(0) }
            var read = false
            guard UserSpace.write(address, UInt64(n), { output in
                read = table.disk.readRun(i, size: size, at: file.offset, into: &output)
            }) else { return .error(14) }
            return read ? .value(UInt64(n)) : .error(5)
        }) {
            result = direct
        } else { result = file.node.contents(copy) ?? .error(9) }
        #else
        result = file.node.contents(copy) ?? .error(9)
        #endif
        if count != 0, case .value(let n) = result {
            file.node.accessed()
            if n != 0, let i = file.node.watchIndex { Table.access { $0.report(i, Inotify.access) } }
        }
        return result
    }

    // _GENERIC_DIRLEN from sys/sys/dirent.h. Include the trailing NUL, then
    // round the complete record up to an eight-byte boundary.
    private static func recordSize(_ nameLength: Int) -> Int { (24 + nameLength + 8) & ~7 }

    private func visit(_ dir: Directory, _ add: (Span<UInt8>, Node) -> Bool) {
        dir.visit(add)
        if case .scratch(let i) = dir, Table.withVolume({ $0[i].descriptorRoot }) {
            for fd in 0..<descriptors.count {
                guard let child = node(fd) else { continue }
                let name: InlineArray<3, UInt8> = [
                    UInt8(48 + fd / 100), UInt8(48 + fd / 10 % 10), UInt8(48 + fd % 10)
                ]
                let start = fd < 10 ? 2 : fd < 100 ? 1 : 0
                if !add(name.span.extracting(start..<3), child) { break }
            }
        }
    }

    private func list(_ file: File, _ r: UserFrame) -> ResultCode {
        guard let dir = file.node.directory else { return .error(20) }
        guard r.x2 <= Int.max else { return .error(22) }
        if case .scratch(let i) = dir, Table.withVolume({ $0[i].links == 0 }) {
            return .error(2) // rmdir left the directory open but detached.
        }
        // Measure whole records before copying. A valid short read need not
        // have writable pages for the entire byte count requested by the user.
        func batch(_ emit: (Int, Int, Span<UInt8>, Node) -> Void) -> Int {
            var offset = 0
            var count = 0
            visit(dir) { name, child in
                let length = Self.recordSize(name.count)
                // d_off is the byte position of the next whole record.
                // Only that boundary (including exact EOF) can resume a scan.
                if offset < file.offset {
                    offset += length
                    return offset <= file.offset
                }
                guard offset == file.offset, count >= 0 else { return false }
                if count + length > Int(r.x2) {
                    if count == 0 { count = -1 }
                    return false
                }
                emit(count, length, name, child)
                count += length
                return true
            }
            return offset == file.offset ? count : -1
        }
        let count = batch { _, _, _, _ in }
        guard count >= 0 else { return .error(22) }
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
        file.node.accessed()
        if count > 0, let i = file.node.watchIndex { Table.access { $0.report(i, Inotify.access) } }
        return .value(UInt64(count))
    }

    static func takeNotificationWake() -> Bool {
        Table.access { table in
            guard table.notify.wake else { return false }
            table.notify.wake = false
            return true
        }
    }

    private func watch(_ r: UserFrame, fd: Int, uid: UInt64) -> ResultCode {
        let mask = UInt32(truncatingIfNeeded: r.x3)
        if r.x8 == 593 && !Inotify.valid(mask) { return .error(22) }
        guard let descriptor = node(fd) else { return .error(9) }
        guard case .notify(let index, _, _) = descriptor else { return .error(22) }
        if r.x8 == 594 {
            return Table.access { table in
                let result = table.notify.queues[index].remove(UInt32(truncatingIfNeeded: r.x1))
                if case .value = result { table.notify.wake = true }
                return result
            }
        }
        let dir = Int(Int32(truncatingIfNeeded: r.x1))
        switch lookup(r.x2, at: dir, uid: uid, follow: mask & Inotify.noFollow == 0) {
        case .error(let e): return .error(e)
        case .missing: return .error(2)
        case .found(let entry):
            if let e = entry.access(4, uid: uid, groups: groups) { return .error(e) }
            if mask & Inotify.onlyDirectory != 0 && entry.directory == nil { return .error(20) }
            let subject: Inotify.Subject
            if entry.mount == 2 {
                subject = .devfs(entry.inode)
            } else {
                guard let i = entry.watchIndex, !Table.onDisk(i),
                      entry.directory != nil || entry.mode & 0o170000 == 0o100000 else { return .error(45) }
                subject = .entry(i)
            }
            return Table.access { $0.notify.queues[index].watch(subject, mask) }
        }
    }

    mutating func semaphore(_ r: UserFrame, uid: UInt64, expired: Bool = false) -> Ksem.Action {
        if r.x8 == 406 {
            let owner = FilePermissions(uid: uid, gid: groups.effective)
            return .done(Table.access { $0.semaphores.lookup(r, attributes: owner, groups: groups, value: 0) })
        }
        if r.x8 == 404 || r.x8 == 405 {
            if r.x8 == 405 && UInt32(truncatingIfNeeded: r.x2) & ~0xa00 != 0 { return .done(.error(22)) }
            let value = UInt32(truncatingIfNeeded: r.x8 == 404 ? r.x1 : r.x4)
            guard value <= Int32.max else { return .done(.error(22)) }
            let mode = (r.x8 == 404 ? 0o770 : r.x3) & ~mask & 0o777
            let owner = FilePermissions(uid: uid, gid: groups.effective, mode: mode)
            let anonymous = r.x8 == 404 || r.x1 == 0
            for fd in 0..<descriptorLimit where descriptors[fd] == nil {
                guard let slot = Table.available() else { return .done(.error(anonymous ? 28 : 23)) }
                // FreeBSD copies out the reserved descriptor before resolving
                // the name. A bad pointer cannot publish an orphaned object.
                guard UserSpace.write(r.x0, 8, { $0.put(0, UInt64(fd)) }) else { return .done(.error(14)) }
                let result = Table.access { $0.semaphores.lookup(r, attributes: owner, groups: groups, value: value) }
                guard case .value(let index) = result else { return .done(result) }
                install(.ksem(Int(index)), flags: Self.closeOnExec | 2, at: fd, slot: slot)
                return .done(.value(0))
            }
            return .done(.error(anonymous ? 28 : 24))
        }
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        guard case .ksem(let i) = node(fd) else { return .done(.error(22)) }
        let action = Table.access { $0.semaphores.operate(i, r, expired: expired) }
        if r.x8 == 400 || r.x8 == 408, case .done(.value) = action { close(fd) }
        return action
    }

    static func finishSemaphoreWait(_ i: Int, acquired: Bool) {
        Table.access { $0.semaphores.finish(i, acquired: acquired) }
    }

    // Keep the semaphore bank separate. Combining its initializer with
    // Table's can materialize the entire volatile volume on the boot stack.
    // As with Table.access, the scheduler holds this borrow on a single CPU
    // and releases it before sleeping or switching to another process.
    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var sysv = SysVSemaphores()
    #else
    private static var sysv = SysVSemaphores()
    #endif
    static func systemV<T>(_ body: (inout SysVSemaphores) -> T) -> T {
        #if hasFeature(Embedded)
        unsafe body(&sysv)
        #else
        body(&sysv)
        #endif
    }

    // FreeBSD sys/kern/vfs_acl.c. ACL checks validate content without
    // modifying the vnode or requiring ownership. Deletes are default-only.
    private func accessList(_ r: UserFrame, fd: Int, uid: UInt64) -> ResultCode {
        let entry: Node
        switch r.x8 {
        case 349, 350, 352, 354:
            if (r.x8 == 350 || r.x8 == 352) && pathOnly(fd) { return .error(9) }
            guard let file = node(fd) else { return .error(9) }
            guard file.mount != 5 else { return .error(22) }
            entry = file
        default:
            switch lookup(r.x0, uid: uid, follow: r.x8 < 425) {
            case .found(let file): entry = file
            case .missing: return .error(2)
            case .error(let e): return .error(e)
            }
        }
        guard entry.mount == 3, let i = entry.watchIndex, let attributes = entry.permissions else {
            return .error(45)
        }
        let type = UInt32(truncatingIfNeeded: r.x1)
        guard type < 4 else { return .error(22) } // no NFSv4 ACLs
        let defaults = type & 1 != 0
        let old = type < 2
        let deleting = r.x8 == 351 || r.x8 == 352 || r.x8 == 427
        if defaults && entry.directory == nil { return .error(deleting ? 20 : 22) }
        var list = FileACL()
        switch r.x8 {
        case 347, 349, 425:
            #if MAC_BIBA
            guard entry.biba.dominates(groups.biba.effective) else { return .error(13) }
            #endif
            list = Table.access { defaults ? $0.attributes[acl: i].defaults : $0.attributes[acl: i].access }
            return list.write(r.x2, old: old, mode: defaults ? nil : attributes.mode)
        case 351, 352, 427:
            guard defaults else { return .error(22) }
        default:
            if let e = FileACL.read(r.x2, old: old, into: &list) { return .error(e) }
            if r.x8 == 353 || r.x8 == 354 || r.x8 == 428 { return .value(0) }
        }
        #if MAC_BIBA
        guard groups.biba.effective.dominates(entry.biba) else { return .error(13) }
        #endif
        guard uid == 0 || uid == attributes.uid else { return .error(1) }
        Table.access { table in
            if defaults {
                table.attributes[acl: i].defaults = list
            } else {
                table.attributes[acl: i].access = list
                let mode = (attributes.mode & ~0o777) | list.mode
                if i < 0 { table.roots[-i - 1].mode = mode }
                else { table.volume[i].attributes.mode = mode }
            }
            if i >= 0, let now = FileTime.now { table.volume[i].times.changed = now }
            table.report(i, Inotify.attrib)
        }
        return .value(0)
    }

    // FreeBSD kern_undelete uses DELETE | DOWHITEOUT. A tmpfs
    // whiteout has no owner vnode. Check write/search on its parent.
    private func undelete(_ path: UInt64, uid: UInt64) -> ResultCode {
        switch lookup(path, uid: uid, changingName: true, follow: false) {
        case .missing(let dir, _, let hidden):
            guard let i = hidden else { return .error(2) }
            if let e = Node.dir(dir).access(3, uid: uid, groups: groups) { return .error(e) }
            Table.withVolume { volume in
                let parent = volume[i].parent
                if parent >= 0, let now = FileTime.now { volume[parent].times.touch(now) }
                volume[i] = TemporaryFile()
            }
            return .value(0)
        case .error(16): return .error(21) // slash-only DELETE has no leaf (EISDIR)
        case .error(let e): return .error(e)
        case .found(let entry):
            if let i = entry.temporaryIndex {
                if let e = deletionPermission(i, uid: uid) { return .error(e) }
            } else if entry.mount == 1 { return .error(30) }
            return .error(17) // EEXIST, including a dangling symlink
        }
    }

    // Resolve under the caller's root and cwd, following the last symlink.
    // Only the private memory disk is a disk provider. Local regular
    // swapfiles require an md(4) mapping on FreeBSD as well.
    func swapTarget(_ path: UInt64, enabling: Bool) -> ResultCode {
        switch lookup(path, uid: 0) {
        case .error(let e): return .error(e)
        case .missing: return .error(2)
        case .found(let node):
            return node == .memoryDisk ? .value(0) : .error(enabling ? 15 : 22)
        }
    }

    #if PACKAGES
    static var quotasEnabled: Bool { Table.access { $0.disk.accounting } }

    private func quotactl(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let type = Int(r.x1 & 255)
        let command = (r.x1 & 0xffff_ffff) >> 8
        let id = r.x2 & 0xffff_ffff
        guard type <= 1 else { return .error(22) }
        Table.access { $0.releaseMappedQuotas() }
        switch command {
        case 0x100: // Q_QUOTAON
            guard uid == 0 else { return .error(1) }
            switch lookup(r.x3, uid: uid) {
            case .missing: return .error(2)
            case .error(let e): return .error(e)
            case .found(let node):
                if node.directory != nil { return .error(21) }
                guard node.mount == 4, case .temporary(let i) = node else { return .error(18) }
                guard node.mode & 0o170000 == 0o100000 else { return .error(13) }
                if Self.quotasEnabled {
                    if Table.access({ $0.retainedQuota }) { return .error(16) }
                    if !Self.sync() { return .error(5) }
                }
                return Table.access { $0.activateQuota(i, type: type) }
            }
        case 0x200, 0x600: // Q_QUOTAOFF and Q_SYNC
            guard command == 0x600 || uid == 0 else { return .error(1) }
            if command == 0x200 && Table.access({ $0.retainedQuota && $0.disk.quotas[type] != nil }) {
                return .error(16)
            }
            guard !Self.quotasEnabled || Self.sync() else { return .error(5) }
            if command == 0x200 { Table.access { $0.disk.quotas[type] = nil } }
            return .value(0)
        case 0xa00: // Q_GETQUOTASIZE
            guard let file = Table.access({ $0.disk.quotas[type] }) else { return .error(22) }
            return UserSpace.write(r.x3, 4) { $0.put(0, UInt64(file.size), width: 4) } ? .value(0) : .error(14)
        case 0x300, 0x700: // Q_GETQUOTA32 and Q_GETQUOTA
            guard uid == 0 || (type == 0 ? id == uid : groups.contains(id)) else { return .error(1) }
            guard id <= Int32.max, let file = Table.access({ $0.disk.quotas[type] }) else { return .error(22) }
            let entry = Table.access { $0.quotaRecord(file, id: id) }
            return UserSpace.write(r.x3, command == 0x300 ? 32 : 64) { entry.record.encode(&$0) }
                ? .value(0) : .error(14)
        case 0x400, 0x500, 0x800, 0x900: // Q_SETQUOTA and Q_SETUSE, both field widths
            guard let input = UserSpace.read(r.x3, command < 0x800 ? 32 : 64, { DataQuota.Record($0) })
                else { return .error(14) }
            guard uid == 0 else { return .error(1) }
            return Table.access { table in
                guard id <= Int32.max, let file = table.disk.quotas[type] else { return .error(22) }
                guard !table.failed else { return .error(30) }
                var change = table.quotaRecord(file, id: id)
                change.record.set(input, usage: command == 0x500 || command == 0x900, id: id, file: file)
                if let e = table.quotaSpace(file, change) { return .error(e) }
                table.publish(file, change)
                return .value(0)
            }
        default: return .error(22)
        }
    }
    #endif

    // Resolve the mount first. Mounts without a quota backend or
    // configurable extended attribute store use the VFS default.
    private func filesystemControl(_ r: UserFrame, uid: UInt64) -> ResultCode {
        if r.x8 == 355 {
            // copyinstr(attrname), LOOKUP(filename), LOOKUP(path), in
            // this order, even for an unknown command or namespace.
            if r.x4 != 0 {
                guard let fits = UserSpace.string(r.x4, limit: 256, tooLong: false, { _ in true })
                else { return .error(14) }
                if !fits { return .error(63) }
            }
            if r.x2 != 0, case .error(let e) = mountID(path: r.x2, uid: uid) { return .error(e) }
        }
        let mount = mountID(path: r.x0, uid: uid)
        if case .error = mount { return mount }
        #if PACKAGES
        if case .value(4) = mount, r.x8 == 148 { return quotactl(r, uid: uid) }
        #endif
        return .error(45)
    }

    // FreeBSD sys/kern/vfs_extattr.c. File calls follow the final link,
    // link calls operate on it, and fd calls operate on the open vnode.
    private func extendedAttribute(_ r: UserFrame, fd: Int, uid: UInt64) -> ResultCode {
        let op: ExtendedAttributes.Operation = switch r.x8 {
        case 356, 371, 412: .set
        case 357, 372, 413: .get
        case 358, 373, 414: .delete
        default: .list
        }
        if op == .list, r.x3 > Int.max { return .error(22) }
        var name = TemporaryFile.Name()
        if op != .list {
            guard let fits = UserSpace.string(r.x2, limit: 256, tooLong: false, { bytes in
                name = TemporaryFile.Name(bytes)
                return true
            }) else { return .error(14) }
            guard fits else { return .error(63) }
        }
        let entry: Node
        switch r.x8 {
        case 371...373, 437:
            guard let open = node(fd) else { return .error(9) }
            guard open.mount != 5 else { return .error(22) }
            entry = open
        default:
            let follow = r.x8 != 439 && !(412...414).contains(r.x8)
            switch lookup(r.x0, uid: uid, follow: follow) {
            case .found(let value): entry = value
            case .missing: return .error(2)
            case .error(let e): return .error(e)
            }
        }
        if op == .set || op == .get, r.x4 > Int.max { return .error(22) }
        if entry.mount == 1 && op.changes { return .error(30) }
        // Both the built-in tmpfs and nmount-created tmpfs use the volatile
        // inode table. A synthetic fdescfs root also has a slot but no EAs.
        guard let i = entry.watchIndex, !Table.onDisk(i),
              i < 0 ? entry.mount == 3 : Table.withVolume({ !$0[i].descriptorRoot })
        else { return .error(45) }
        switch entry.mode & 0o170000 {
        case 0o040000, 0o100000, 0o120000: break
        default: return .error(45)
        }
        #if MAC_BIBA
        if op.changes {
            guard groups.biba.effective.dominates(entry.biba) else { return .error(13) }
        } else if !entry.biba.dominates(groups.biba.effective) { return .error(13) }
        #endif
        let namespace = UInt32(truncatingIfNeeded: r.x1)
        // tmpfs uses extattr_check_cred. USER changes require VWRITE,
        // including its read-only mount check. SYSTEM uses the separate
        // PRIV_VFS_EXTATTR_SYSTEM privilege even on a read-only tmpfs.
        if namespace == 1 {
            if let e = entry.access(op.changes ? 2 : 4, uid: uid, groups: groups) { return .error(e) }
        } else if namespace != 2 || uid != 0 { return .error(1) }
        return Table.access { table in
            let result = table.attributes.apply(
                op, index: i, namespace: UInt8(namespace), name: name.bytes.span.extracting(0..<name.count),
                data: op == .list ? r.x2 : r.x3, count: op == .list ? r.x3 : r.x4)
            if op.changes, case .value = result {
                if i >= 0, let now = FileTime.now { table.volume[i].times.changed = now }
                table.report(i, Inotify.attrib)
            }
            return result
        }
    }

    // Notification ownership belongs to the process and the registering
    // descriptor. Neither an inherited alias nor another fd cancels it.
    private var notifyingPID: UInt64 = 0

    static func cancelMQ(_ tid: UInt64) {
        if let slot = PosixMQ.access({ $0.cancel(tid) }) { Table.release(slot) }
    }

    mutating func messageQueue(_ r: UserFrame, pid: UInt64, tid: UInt64, uid: UInt64,
                               retry: Bool, timeoutError: UInt64?) -> PosixMQ.Outcome {
        if retry {
            let (result, slot) = PosixMQ.access { $0.retry(r, tid: tid, expired: timeoutError != nil) }
            if let slot { Table.release(slot) }
            return result
        }
        if r.x8 == 462 {
            return .done(PosixMQ.access { $0.named(r, mask: mask, uid: uid, groups: groups) })
        }
        if r.x8 == 457 {
            for fd in 0..<descriptorLimit where descriptors[fd] == nil {
                guard let slot = Table.available() else { return .done(.error(23)) }
                let found = PosixMQ.access { $0.named(r, mask: mask, uid: uid, groups: groups) }
                guard case .value(let index) = found else { return .done(found) }
                install(.mq(Int(index)), flags: Self.closeOnExec | UInt32(r.x1 & 7), at: fd, slot: slot)
                return .done(.value(UInt64(fd)))
            }
            return .done(.error(24))
        }
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        guard fd >= 0 && fd < descriptors.count, let slot = descriptors[fd]?.slot,
              let file = Table.file(slot), case .mq(let i) = file.node else { return .done(.error(9)) }
        if r.x8 == 458 {
            if r.x1 != 0 {
                guard let flags = UserSpace.read(r.x1, 64, { Self.fileWord($0, 0) }) else { return .done(.error(14)) }
                guard flags & ~4 == 0 else { return .done(.error(22)) }
                Table.access { $0.files[slot]?.flags = (file.flags & ~4) | UInt32(flags) }
            }
            return .done(PosixMQ.access { $0.attributes(i, r.x2, flags: file.flags) })
        }
        if r.x8 == 461 {
            notifyingPID = pid
            return PosixMQ.access { $0.notify(i, address: r.x1, pid: pid, fd: fd) }
        }
        let result = PosixMQ.access {
            $0.start(i, slot: slot, flags: file.flags, tid: tid, request: r, timeoutError: timeoutError)
        }
        if case .sleep = result { Table.retain(slot) }
        return result
    }

    private mutating func specialDescriptor(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let kind = UInt32(truncatingIfNeeded: r.x0)
        if kind == 2 { // SPECIALFD_INOTIFY
            guard r.x2 == 4 else { return .error(22) }
            guard let flags = UserSpace.read(r.x1, 4, { bytes in
                UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            }) else { return .error(14) }
            guard flags & ~(Self.closeOnExec | 4) == 0 else { return .error(22) }
            for fd in 0..<descriptorLimit where descriptors[fd] == nil {
                guard let slot = Table.available(), let i = Table.access({ $0.notify.allocate() })
                else { return .error(23) }
                install(.notify(i, uid: UInt32(truncatingIfNeeded: uid), gid: UInt32(truncatingIfNeeded: groups.effective)),
                        flags: flags, at: fd, slot: slot)
                return .value(UInt64(fd))
            }
            return .error(24)
        }
        guard kind == 1, r.x2 == 8 else { return .error(22) }
        guard let request = UserSpace.read(r.x1, 8, { Self.fileWord($0, 0) }) else { return .error(14) }
        let flags = UInt32(request >> 32)
        guard flags & ~(Self.closeOnExec | 5) == 0 else { return .error(22) }
        for fd in 0..<descriptorLimit where descriptors[fd] == nil {
            guard let slot = Table.available() else { return .error(23) }
            install(.event(slot, semaphore: flags & 1 != 0), flags: (flags & ~1) | 2,
                    at: fd, slot: slot)
            Table.access { $0.files[slot]?.counter = request & 0xffff_ffff }
            return .value(UInt64(fd))
        }
        return .error(24)
    }

    private mutating func newTimer(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let clock = UInt32(truncatingIfNeeded: r.x0), flags = UInt32(truncatingIfNeeded: r.x1)
        guard clock == 0 || clock == 4 || clock == 5, flags & ~(Self.closeOnExec | 4) == 0
        else { return .error(22) }
        guard (1000...16_000_000_000).contains(SystemInfo.frequency),
              clock != 0 || SystemInfo.realtime != nil else { return .error(5) }
        for fd in 0..<descriptorLimit where descriptors[fd] == nil {
            guard let slot = Table.available() else { return .error(23) }
            Table.access { table in
                table.timers[slot] = TimerFD(inode: table.nextTimerInode, uid: uid, gid: groups.effective,
                                             realtime: clock == 0)
                table.nextTimerInode &+= 1
            }
            install(.timer(slot), flags: flags, at: fd, slot: slot)
            return .value(UInt64(fd))
        }
        return .error(24)
    }

    private func timerControl(_ fd: Int, _ r: UserFrame) -> ResultCode {
        var spec: TimerFD.Spec?
        if r.x8 == 587 {
            guard let request = UserSpace.read(r.x2, 32, { bytes in
                TimerFD.Spec(interval: FileTime(seconds: Self.fileWord(bytes, 0), nanos: Self.fileWord(bytes, 8)),
                             value: FileTime(seconds: Self.fileWord(bytes, 16), nanos: Self.fileWord(bytes, 24)))
            }) else { return .error(14) }
            guard UInt32(truncatingIfNeeded: r.x1) & ~3 == 0, request.valid else { return .error(22) }
            spec = request
        }
        guard let file = node(fd) else { return .error(9) }
        guard case .timer(let slot) = file else { return .error(22) }
        return Table.access { $0.timers[slot]!.control(spec, absolute: r.x1 & 1 != 0,
                                                      cancel: r.x1 & 2 != 0,
                                                      output: r.x8 == 587 ? r.x3 : r.x1) }
    }

    static func clockChanged(from old: FileTime, to new: FileTime) {
        Table.access { table in
            for i in 0..<table.timers.count { table.timers[i]?.jump(from: old, to: new) }
        }
    }

    // Sleep on the open description. Another thread may replace the fd
    // while the scheduler is waiting for a post-fork or duplicated handle.
    func timerSlot(_ r: UserFrame) -> Int? {
        guard waitingFIFO == nil, r.x8 == 3 || r.x8 == 120,
              case .timer(let slot) = node(Int(Int32(truncatingIfNeeded: r.x0)))
        else { return nil }
        return slot
    }

    static func timerWait(_ slot: Int, retain: Bool, deadline: inout UInt64?) -> Bool {
        guard let file = Table.file(slot), file.flags & 4 == 0 else { return false }
        if retain { Table.retain(slot) }
        let sample = Table.access { $0.timers[slot]!.sample() }
        deadline = sample.count == 0 ? sample.deadline : clock_ticks()
        return true
    }

    // Once a read/write sleeps it owns one open-description reference.
    // No descriptor number or capability grant is carried across the wait.
    func waitForIO(_ r: UserFrame, held: inout Int?, deadline: inout UInt64?) -> Bool {
        if let slot = held {
            guard let file = Table.file(slot), file.flags & 4 == 0 else { return false }
            if case .timer = file.node {
                return Self.timerWait(slot, retain: false, deadline: &deadline)
            }
            if let deadline { return clock_ticks() < deadline }
            return true
        }
        if let timer = timerSlot(r) {
            guard Self.timerWait(timer, retain: true, deadline: &deadline) else { return false }
            held = timer
            return true
        }
        guard shouldBlock(r, deadline: &deadline) else { return false }
        // Named FIFO rendezvous have a separate reference and retry path.
        guard waitingFIFO == nil, r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121 else { return true }
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        guard fd >= 0, fd < descriptors.count, let slot = descriptors[fd]?.slot,
              let file = Table.file(slot) else { return false }
        switch file.node {
        case .channel, .event, .notify, .pty: break
        #if NETWORK
        case .inet: break
        #if LOCAL_SOCKETS
        case .local: break
        #endif
        #endif
        default: return true
        }
        Table.retain(slot)
        held = slot
        return true
    }

    static func releaseIO(_ slot: Int) { Table.release(slot) }

    mutating func resumeIO(_ slot: Int, _ r: UserFrame, uid: UInt64, pid: UInt64) -> ResultCode {
        guard let file = Table.file(slot) else { return .error(9) }
        switch file.node {
        case .timer: return Self.timerRead(slot, r)
        case .event(let index, let semaphore):
            return Self.eventIO(r, slot: index, semaphore: semaphore, count: file.counter)
        case .notify(let index, _, _):
            return Table.access { $0.notify.queues[index].read(r.x1, r.x2) }
        case .pty(let i, let master):
            return Self.terminalIO(i, master: master, r)
        case .channel(let i, _, _): return Self.channelIO(i, r)
        #if NETWORK
        case .inet(let i, _, _): return Network.call(r, index: i, nonblocking: file.flags & 4 != 0)
        #if LOCAL_SOCKETS
        case .local(let i, _, _):
            return localIO(i, r, uid: uid, pid: pid, realUID: nil, realGID: nil)
        #endif
        #endif
        default: return .error(9)
        }
    }

    private static func terminalIO(_ index: Int, master: Bool, _ r: UserFrame) -> ResultCode {
        Pseudoterminal.withPair(index) { terminal in
            if r.x8 == 4 { return terminal.write(master: master, address: r.x1, length: r.x2) }
            if r.x8 == 121 {
                return vectors(r, start: 0) { address, length, _ in
                    terminal.write(master: master, address: address, length: length)
                }
            }
            var end = false
            if r.x8 == 3 {
                return terminal.read(master: master, address: r.x1, length: r.x2, offset: 0, end: &end)
            }
            return vectors(r, start: 0) { address, length, offset in
                if end { return .value(0) }
                return terminal.read(master: master, address: address, length: length, offset: offset, end: &end)
            }
        }
    }

    private static func channelIO(_ i: Int, _ r: UserFrame) -> ResultCode {
        switch r.x8 {
        case 3: return Pipes.read(i, r.x1, r.x2)
        case 4: return Pipes.write(i, r.x1, r.x2)
        case 120:
            if let socket = Pipes.socketInfo(i), socket.seqpacket || socket.datagram {
                return readPacket(i, r, flags: 0, datagram: socket.datagram)
            }
            return vectors(r, start: 0) { address, length, _ in Pipes.read(i, address, length) }
        case 121: return Pipes.writev(i, r.x1, r.x2)
        default: return .error(22)
        }
    }

    static func timerRead(_ slot: Int, _ r: UserFrame) -> ResultCode {
        eventIO(r, slot: slot, semaphore: false, count: 0, timer: true)
    }

    private mutating func timerSample(_ slot: Int) -> TimerFD.Sample {
        let sample = Table.access { $0.timers[slot]!.sample() }
        if let due = sample.deadline { pollTimer = min(pollTimer ?? due, due) }
        return sample
    }

    // Both timerfd and eventfd transfer one native 64-bit word across
    // iovecs. FreeBSD timerfd consumes it before attempting copyout.
    private static func eventIO(_ r: UserFrame, slot: Int, semaphore: Bool, count: UInt64,
                                timer: Bool = false) -> ResultCode {
        let writing = r.x8 == 4 || r.x8 == 121
        var value: UInt64 = writing ? 0 : (semaphore ? 1 : count)
        struct Chunk {
            var address: UInt64 = 0
            var length: UInt64 = 0
        }
        var chunks = InlineArray<8, Chunk>(repeating: Chunk())
        if r.x8 == 3 || r.x8 == 4 {
            guard r.x2 >= 8 && r.x2 <= Int.max else { return .error(22) }
            chunks[0] = Chunk(address: r.x1, length: 8)
        } else {
            // A short vector must fail before the first byte of copyout.
            let moved = vectors(r, start: 0) { address, length, offset in
                if offset == 8 { return .value(0) }
                let n = min(length, UInt64(8 - offset))
                chunks[offset] = Chunk(address: address, length: n)
                return .value(n)
            }
            if case .error = moved { return moved }
            guard case .value(8) = moved else { return .error(22) }
        }
        if timer {
            let reply = Table.access { $0.timers[slot]!.consume() }
            guard case .value(let ticks) = reply, ticks != 0 else { return reply }
            value = ticks
        }
        if !writing && (timer ? value : count) == 0 { return .error(35) }
        for offset in 0..<8 where chunks[offset].length != 0 {
            let part = chunks[offset]
            if writing {
                guard UserSpace.read(part.address, part.length, { bytes in
                    for i in 0..<bytes.count { value |= UInt64(bytes[i]) << (8 * (offset + i)) }
                    return true
                }) == true else { return .error(14) }
            } else {
                guard UserSpace.write(part.address, part.length, { bytes in
                    bytes.put(0, value >> (8 * offset), width: Int(part.length))
                }) else { return .error(14) }
            }
        }
        if timer { return .value(8) }
        guard value != .max else { return .error(22) }
        if writing && .max - count <= value { return .error(35) }
        Table.access {
            $0.files[slot]?.counter = writing ? count + value : count - value
            $0.files[slot]?.eventRevision &+= 1
        }
        return .value(8)
    }

    // A prison holds its own reference to the resolved directory. Replacing
    // a pathname cannot redirect future attachments to another inode.
    struct JailRoot {
        private var dir = Directory.root

        mutating func resolve(_ path: Span<UInt8>, fs: borrowing Filesystem) -> UInt64? {
            switch fs.resolve(path, uid: 0) {
            case .missing: return 2
            case .error(let e): return e
            case .found(let node):
                guard let target = node.directory else { return 20 }
                dir = target
                return nil
            }
        }

        func pin(_ delta: Int) { dir.pin(delta) }

        func attach(_ fs: inout Filesystem) {
            fs.firstRoot = dir
            dir.pin(1)
            fs.root = dir
            dir.pin(1)
            fs.setWorkingDirectory(dir)
        }
    }

    var canJoinJail: Bool {
        guard root == .root && firstRoot == nil else { return false }
        for i in 0..<descriptors.count {
            guard let entry = node(i) else { continue }
            switch entry {
            case .console, .null, .zero, .random, .tty, .pty, .jail: break
            case .channel(let i, _, _) where Pipes.socketInfo(i) == nil: break
            default: return false
            }
        }
        return true
    }

    // A dead descriptor remains a real fd until the last close. Clear
    // its ticket on removal so an owning fd cannot remove a reused slot.
    static func retireJail(_ ticket: UInt64) {
        Table.access { table in
            for i in 0..<table.files.count {
                if case .jail(let held, _) = table.files[i]?.node, held == ticket {
                    table.files[i]?.node = .jail(0, privileged: false)
                }
            }
            table.closedJails &= ~(1 << ((ticket >> 20) & 7))
        }
    }

    static func takeJailClose() -> Int? {
        Table.access { table in
            guard table.closedJails != 0 else { return nil }
            let i = table.closedJails.trailingZeroBitCount
            table.closedJails &= table.closedJails - 1
            return i
        }
    }

    mutating func installJail(_ ticket: UInt64, privileged: Bool, owning: Bool, address: UInt64) -> ResultCode {
        for fd in 0..<descriptorLimit where descriptors[fd] == nil {
            guard let slot = Table.available() else { return .error(23) }
            guard UserSpace.write(address, 4, { $0.put(0, UInt64(fd), width: 4) }) else { return .error(14) }
            install(.jail(ticket, privileged: privileged), flags: privileged ? 2 : 0, at: fd, slot: slot)
            if owning { Table.access { $0.files[slot]?.jailOwner = true } }
            return .value(0)
        }
        return .error(24)
    }

    func jailTicket(_ descriptor: UInt64, privileged: Bool) -> ResultCode {
        guard let n = node(Int(Int32(truncatingIfNeeded: descriptor))) else { return .error(9) }
        guard case .jail(let ticket, let owner) = n else { return .error(22) }
        if ticket == 0 { return .error(2) }
        if privileged && !owner { return .error(1) }
        return .value(ticket)
    }

    mutating func installProcess(_ index: Int, uid: UInt64, gid: UInt64, flags: UInt64) -> ResultCode {
        guard index >= 0 && index < 64 else { return .error(35) }
        for fd in 0..<descriptorLimit where descriptors[fd] == nil {
            guard let slot = Table.available() else { return .error(23) }
            Table.access {
                if $0.processes[index] != nil { $0.processes[index]?.opens += 1 }
                else { $0.processes[index] = ProcessDescription(uid: uid, gid: gid) }
                $0.closedProcesses &= ~(1 << index)
            }
            install(.process(index), flags: (flags & 2 != 0 ? Self.closeOnExec : 0) | 2, at: fd, slot: slot)
            if flags & 8 == 0 {
                descriptors[fd]?.capability.removeTraceRight()
                hasLimits = true
            }
            Table.access { $0.files[slot]?.processDaemon = flags & 1 != 0 }
            return .value(UInt64(fd))
        }
        return .error(24)
    }

    func processID(_ descriptor: UInt64, forWait: Bool = false) -> ResultCode {
        guard let n = node(Int(Int32(truncatingIfNeeded: descriptor))) else { return .error(9) }
        guard case .process(let i) = n else { return .error(forWait ? 22 : 9) }
        return .value(UInt64(i + 1))
    }

    static func updateProcess(_ index: Int, uid: UInt64, gid: UInt64, exited: Bool) {
        Table.access {
            $0.processes[index]?.uid = uid
            $0.processes[index]?.gid = gid
            $0.processes[index]?.exited = exited
        }
    }

    // pdwait takes its own reference across sleeps, so another thread can
    // close or replace the original fd without changing the wait target.
    struct ProcessHold {
        let index: Int
        fileprivate let slot: Int
    }

    func retainProcess(_ descriptor: UInt64, index: Int) -> ProcessHold? {
        let fd = Int(Int32(truncatingIfNeeded: descriptor))
        guard case .process(let i) = node(fd), i == index, let entry = descriptors[fd] else { return nil }
        Table.retain(entry.slot)
        return ProcessHold(index: i, slot: entry.slot)
    }

    static func releaseProcess(_ hold: ProcessHold) { Table.release(hold.slot) }

    static func takeProcessClose() -> (index: Int, kill: Bool, last: Bool)? {
        Table.access { table in
            let events = table.closedProcesses | table.killProcesses
            guard events != 0 else { return nil }
            let i = events.trailingZeroBitCount
            let bit: UInt64 = 1 << i
            let kill = table.killProcesses & bit != 0
            let last = table.closedProcesses & bit != 0
            table.closedProcesses &= ~bit
            table.killProcesses &= ~bit
            return (i, kill, last)
        }
    }

    // pddupfd and SCM_RIGHTS both transfer an existing description without
    // re-opening a pathname. Neither can acquire a privileged device.
    func transferable(_ fd: Int, over transport: Int? = nil) -> ResultCode {
        guard fd >= 0, fd < descriptors.count, let descriptor = descriptors[fd],
              let file = Table.file(descriptor.slot) else { return .error(9) }
        // Only SCM_RIGHTS carries the complete descriptor capability.
        guard transport != nil || !descriptor.capability.restricted else { return .error(93) }
        switch file.node {
        #if NETWORK && LOCAL_SOCKETS
        case .local(let socket, _, _):
            guard let transport, Table.access({ $0.local.mayPass(socket, over: transport) }) else { return .error(45) }
        #endif
        case .motd, .binary, .world, .temporary, .base, .null, .zero, .ksem, .timer, .process, .mq, .shm: break
        // A terminal belongs to its open file description. Transfer the
        // retained slot and its rights, never reopen the recipient's tty.
        case .pty:
            guard transport != nil else { return .error(45) }
        case .console:
            // Do not export the bootstrap console's read-only input.
            // Output-only sends are attenuated in localIO.
            guard transport != nil, file.flags & 3 == 2 else { return .error(45) }
        case .channel(let i, _, _) where Pipes.socketInfo(i) == nil: break
        default: return .error(45)
        }
        return .value(UInt64(descriptor.slot))
    }

    mutating func importDescriptor(_ result: ResultCode) -> ResultCode {
        guard case .value(let source) = result else { return result }
        guard let slot = Int(exactly: source),
              Table.access({ slot < $0.files.count && $0.files[slot] != nil }) else { return .error(9) }
        for fd in 0..<descriptorLimit where descriptors[fd] == nil {
            Table.retain(slot)
            descriptors[fd] = Descriptor(slot: slot, closeOnExec: true)
            return .value(UInt64(fd))
        }
        return .error(24)
    }

    private mutating func newQueue(_ flags: UInt64, uid: UInt64) -> ResultCode {
        guard flags & ~1 == 0 else { return .error(22) } // KQUEUE_CLOEXEC
        for fd in 0..<descriptorLimit where descriptors[fd] == nil {
            guard let slot = Table.available(), let index = Kqueue.allocate() else { return .error(23) }
            install(.kqueue(index), flags: (flags == 1 ? Self.closeOnExec : 0) | 2, at: fd, slot: slot, chargeUID: uid)
            queueFDs += 1
            return .value(UInt64(fd))
        }
        return .error(24)
    }

    private mutating func eventStatus(_ fd: Int, writing: Bool) -> Kqueue.Status? {
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
              handle.capability.allows(0, 32),
              let file = Table.file(handle.slot) else { return nil }
        if file.pathOnly && !file.pathEvents { return nil }
        if case .pty(let i, let master) = file.node {
            return Pseudoterminal.withPair(i) { $0.status(master: master, writing: writing) }
        }
        if case .notify(let i, _, _) = file.node {
            if writing { return nil }
            return Table.access { table in
                let n = table.notify.queues[i].bytes
                return Kqueue.Status(data: n, ready: n != 0, revision: table.notify.queues[i].revision)
            }
        }
        if case .timer(let i) = file.node {
            guard !writing else { return nil }
            let sample = timerSample(i)
            return Kqueue.Status(data: sample.count, ready: sample.count > 0, revision: sample.revision)
        }
        if case .event = file.node {
            let data = writing ? UInt64.max - 1 - file.counter : file.counter
            return Kqueue.Status(data: data, ready: data > 0, revision: file.eventRevision)
        }
        if case .mq(let i) = file.node {
            return PosixMQ.access {
                let ready = $0.readiness(i, events: writing ? 4 : 1) != 0
                return Kqueue.Status(data: 0, ready: ready, revision: $0.revision)
            }
        }
        if case .revoked = file.node { return Kqueue.Status(data: 0, eof: true, ready: true) }
        if case .process = file.node { return nil }
        if case .kqueue = file.node { return nil } // no recursion into the queue bank
        if case .ksem = file.node { return nil }
        #if NETWORK && LOCAL_SOCKETS
        if case .local(let index, _, _) = file.node,
           let status = Table.access({ $0.local.event(index, writing: writing) }) { return status }
        #endif
        if case .channel(let index, _, _) = file.node {
            pipeInterests.watch(index, writing: writing)
            let status = Pipes.event(index, writing: writing)
            return Kqueue.Status(data: status.data, eof: status.eof,
                                 ready: status.ready, revision: status.revision,
                                 detachedWriter: writing && status.eof && Pipes.socketInfo(index) == nil)
        }
        if let fifo = file.fifo {
            guard writing ? fifo.mode != 0 : fifo.mode != 1 else { return nil }
            pipeInterests.watch(writing ? fifo.output : fifo.input, writing: writing)
            let status = Pipes.event(writing ? fifo.output : fifo.input, writing: writing)
            return Kqueue.Status(data: status.data, eof: status.eof && fifo.connected,
                                 ready: status.ready, revision: status.revision)
        }
        if !file.stream {
            pipeInterests.regularFile = true
            let size = file.node.size
            let remain = size - min(size, UInt64(file.offset))
            let inode = file.node.temporaryIndex.flatMap { Table.onDisk($0) ? nil : $0 }
            return Kqueue.Status(data: writing ? 0 : remain, ready: writing || remain > 0, vnode: inode)
        }
        let events: UInt16 = writing ? 4 : 1
        let bits = readiness(fd, events) ?? 0
        return Kqueue.Status(data: bits & events != 0 ? 1 : 0, eof: bits & 0x18 != 0, ready: bits & events != 0)
    }

    mutating func kevent(_ r: UserFrame, wait: inout Kqueue.Wait, wakeAt: inout UInt64?,
                         retry: Bool, now: UInt64, hz: UInt64, owner: UInt64,
                         target: Kqueue.ProcessProbe) -> ResultCode? {
        guard let file = node(Int(Int32(truncatingIfNeeded: r.x0))) else { return .error(9) }
        guard case .kqueue(let index) = file else { return .error(22) }
        pollTimer = nil
        pollConsole = false
        let result = Kqueue.call(index, r, wait: &wait, wakeAt: &wakeAt, retry: retry, now: now, hz: hz,
                                 owner: owner, target: target) {
            eventStatus($0, writing: $1)
        }
        if result == nil, let due = pollTimer { wakeAt = min(wakeAt ?? due, due) }
        return result
    }

    func eventDenied(_ fd: Int) -> Bool {
        guard fd >= 0, fd < descriptors.count, let d = descriptors[fd] else { return false }
        return !d.capability.allows(0, 32)
    }

    // Shared, non-blocking readiness query for select and poll. A nil
    // result reports an interrupted terminal read to the syscall boundary.
    mutating func readiness(_ fd: Int, _ events: UInt16) -> UInt16? {
        if fd < 0 { return 0 }
        guard fd < descriptors.count, let handle = descriptors[fd],
              handle.capability.allows(0, 32),
              let file = Table.file(handle.slot), !file.pathOnly else { return 0x20 } // POLLNVAL
        if let fifo = file.fifo {
            if events & 0x41 != 0 { pipeInterests.watch(fifo.input, writing: false) }
            if events & 4 != 0 { pipeInterests.watch(fifo.output, writing: true) }
            return fifo.poll(events)
        }
        switch file.node {
        case .revoked: return events & ~UInt16(0x1ff) == 0 ? 0x10 | (events & 0x41) : 0x20
        #if NETWORK
        case .inet(let index, _, _): return Network.poll(index, events)
        #if INTERFACES
        case .control(let index, _, _): return Interfaces.poll(index, events)
        #endif
        #endif
        #if GRAPHICS && FRAMEBUFFER
        #if arch(arm64) && XFCE && !GOP
        case .devctl: return DisplayEvents.ready ? events & 0x41 : 0
        #endif
        case .drm: return 0 // no asynchronous page flips
        case .framebuffer: return events & 0x41 // read returns EOF
        case .video: return Framebuffer.ready(mouse: false) ? events & 0x41 : 0
        case .mouse: return Framebuffer.ready(mouse: true) ? events & 0x41 : 0
        #endif
        #if NETWORK && LOCAL_SOCKETS
        case .local(let i, _, _): return Table.access { $0.local.poll(i, events) }
        #endif
        case .pty(let i, let master):
            return Pseudoterminal.withPair(i) { $0.poll(master: master, events: events) }
        case .notify(let i, _, _):
            return Table.access { $0.notify.queues[i].count > 0 ? events & 0x41 : 0 }
        case .event(let index, _):
            guard let count = Table.file(index)?.counter else { return 0x20 }
            return events & ((count > 0 ? 0x41 : 0) | (count < UInt64.max - 1 ? 4 : 0))
        case .mq(let i): return PosixMQ.access { $0.readiness(i, events: events) }
        case .jail(let ticket, _): return ticket == 0 ? 0x10 : 0
        case .process(let index):
            return Table.access { $0.processes[index]?.exited == true ? 0x10 : 0 }
        case .timer(let index):
            return events & 0x41 != 0 && timerSample(index).count != 0 ? events & 0x41 : 0
        case .kqueue(let index):
            var timer: UInt64?
            let ready = Kqueue.readable(index, now: clock_ticks(), next: &timer) { eventStatus($0, writing: $1) }
            if let timer { pollTimer = min(pollTimer ?? timer, timer) }
            return ready ? events & 0x41 : 0
        case .channel(let index, _, _):
            if events & 0x41 != 0 { pipeInterests.watch(index, writing: false) }
            if events & 4 != 0 { pipeInterests.watch(index, writing: true) }
            return Pipes.poll(index, events)
        case .ksem: return events & ~UInt16(0x1ff) == 0 ? events & 0x45 : 0x20
        case .console:
            var ready = events & 4 // synchronous output
            if events & 0x41 != 0 {
                pollConsole = true
                switch line.prepare(nonblocking: true) {
                case nil: ready |= events & 0x41
                case 4: return nil
                default: break
                }
            }
            return ready
        default: return events & ~UInt16(0x1ff) == 0 ? events & 0x45 : 0
        }
    }

    // FreeBSD pollfd is { int fd, short events, short revents }. Poll
    // checks availability independently of O_NONBLOCK. The scheduler owns
    // waiting and timeout handling, so this scan must never block.
    mutating func poll(_ r: UserFrame) -> ResultCode {
        let count = Int(UInt32(truncatingIfNeeded: r.x1))
        guard count <= 1024 else { return .error(22) } // FD_SETSIZE
        if count == 0 { return .value(0) }
        var total: UInt64 = 0
        var interrupted = false
        let ok = UserSpace.write(r.x0, UInt64(count * 8)) { data in
            for i in 0..<count {
                let offset = i * 8
                var bits: UInt32 = 0
                for j in 0..<4 { bits |= UInt32(data[offset + j]) << (8 * j) }
                let fd = Int(Int32(bitPattern: bits))
                let events = UInt16(data[offset + 4]) | (UInt16(data[offset + 5]) << 8)
                guard let ready = readiness(fd, events) else { interrupted = true; return }
                data.put(offset + 6, UInt64(ready), width: 2)
                if ready != 0 { total += 1 }
            }
        }
        guard ok else { return .error(14) }
        return interrupted ? .error(4) : .value(total)
    }

    func waitingOnConsole(_ r: UserFrame) -> Bool {
        r.x8 == 3 && waitingFIFO == nil && node(Int(Int32(truncatingIfNeeded: r.x0))) == .console
    }

    private func ioNode(_ descriptor: UInt64, held: Int?) -> Node? {
        if let held { return Table.file(held)?.node }
        return node(Int(Int32(truncatingIfNeeded: descriptor)))
    }

    func waitingOnPipe(_ r: UserFrame, held: Int? = nil) -> Bool {
        guard r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121 else { return false }
        if waitingFIFO != nil { return true }
        guard case .channel(let i, _, _) = ioNode(r.x0, held: held) else { return false }
        return Pipes.socketInfo(i) == nil
    }

    // A pipe endpoint owns its incoming queue. Reading it frees space for
    // the peer writer; writing it makes the peer reader ready. A retained
    // open description keeps the endpoint stable across fd replacement.
    enum IOChange {
        case rescan, regularFile, pipe(Int, writing: Bool)
    }

    func ioChange(_ r: UserFrame, held: Int?) -> IOChange {
        guard r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121 else { return .rescan }
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        guard let slot = held ?? (fd >= 0 && fd < descriptors.count ? descriptors[fd]?.slot : nil),
              let file = Table.file(slot) else { return .rescan }
        if case .channel(let index, _, _) = file.node, Pipes.socketInfo(index) == nil {
            return .pipe(index ^ 1, writing: r.x8 == 3 || r.x8 == 120)
        }
        return file.stream ? .rescan : .regularFile
    }

    // Wake decisions use the pinned description. The original fd may
    // already name a different file. Never read a sleeping VM's user data.
    static func canRetryIO(_ slot: Int, writing: Bool, remaining: UInt64) -> Bool {
        guard let file = Table.file(slot), file.flags & 4 == 0 else { return true }
        switch file.node {
        case .channel(let index, _, _) where Pipes.socketInfo(index) == nil:
            return Pipes.canRetry(index, writing: writing, remaining: remaining)
        case .pty(let index, let master):
            return Pseudoterminal.withPair(index) {
                $0.poll(master: master, events: writing ? 4 : 1) != 0
            }
        case .event:
            return writing ? file.counter < UInt64.max - 1 : file.counter != 0
        case .notify(let index, _, _):
            return Table.access { $0.notify.queues[index].count > 0 }
        default: return true
        }
    }

    static func waitingPipeEndpoint(_ held: Int) -> Int? {
        guard let file = Table.file(held),
              case .channel(let index, _, _) = file.node,
              Pipes.socketInfo(index) == nil else { return nil }
        return index
    }

    // Nonblocking flags take precedence. After an unrelated wakeup retry
    // the I/O first, preserving the original deadline if it still blocks.
    func shouldBlock(_ r: UserFrame, deadline: inout UInt64?) -> Bool {
        guard shouldBlock(r) else { return false }
        if let deadline { return clock_ticks() < deadline }
        let timeouts: Pipes.Timeouts
        switch node(Int(Int32(truncatingIfNeeded: r.x0))) {
        #if NETWORK && LOCAL_SOCKETS
        case .local(let i, _, _): timeouts = Table.access { $0.local.timeouts(i) }
        #endif
        case .channel(let i, _, _): timeouts = Pipes.withTimeouts(i) { $0 }
        default: return true
        }
        let sending = r.x8 == 4 || r.x8 == 28 || r.x8 == 121 || r.x8 == 133
        let us = sending ? timeouts.send : timeouts.receive
        if us > 0 {
            let duration = FileTime(seconds: us / 1_000_000, nanos: us % 1_000_000 * 1000)
            let now = clock_ticks()
            deadline = now + min(duration.ticks(SystemInfo.frequency), UInt64.max - now)
        }
        return true
    }

    // Called only after EAGAIN, before exposing it to userspace. The
    // scheduler retries the same syscall after restoring this process.
    func shouldBlock(_ r: UserFrame) -> Bool {
        if waitingFIFO != nil { return true }
        // flock uses LOCK_NB independently of the descriptor's O_NONBLOCK.
        if r.x8 == 131 { return r.x1 & 4 == 0 }
        if r.x8 == 92 { return r.x1 == 13 } // F_SETLKW
        if r.x8 == 5 || r.x8 == 298 || r.x8 == 499 {
            let flags = r.x8 == 499 ? r.x2 : r.x1
            return flags & 0x30 != 0 && flags & 4 == 0
        }
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
              let file = Table.file(handle.slot), file.flags & 4 == 0 else { return false }
        switch file.node {
        #if NETWORK
        #if INTERFACES
        case .control:
            return r.x8 == 3 || (r.x8 == 27 && r.x2 & 0x80 == 0) || (r.x8 == 29 && r.x3 & 0x80 == 0)
        #endif
        case .inet:
            switch r.x8 {
            case 472...474: return r.sctpBlocking
            case 29, 133: return r.x3 & 0x80 == 0
            case 27, 28: return r.x2 & 0x80 == 0
            case 3, 4, 30, 98, 120, 121, 541: return true
            default: return false
            }
        #endif
        #if GRAPHICS && FRAMEBUFFER
        case .video, .mouse, .devctl: return r.x8 == 3
        #endif
        #if NETWORK && LOCAL_SOCKETS
        case .local:
            switch r.x8 {
            case 27, 28: return r.x2 & 0x80 == 0
            case 29, 133: return r.x3 & 0x80 == 0
            case 3, 4, 30, 120, 121, 541: return true
            default: return false
            }
        #endif
        case .notify: return r.x8 == 3
        case .event: return r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121
        case .pty: return r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121
        case .console: return r.x8 == 3 || r.x8 == 120
        case .channel:
            if r.x8 == 29 || r.x8 == 133 { return r.x3 & 0x80 == 0 } // MSG_DONTWAIT
            if r.x8 == 27 || r.x8 == 28 { return r.x2 & 0x80 == 0 }
            return r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121
        default: return false
        }
    }

    // All chmod, chown and chflags variants change the same backing
    // metadata whether selected by pathname, directory fd or open fd.
    private func changeAttributes(_ r: UserFrame, fd: Int, uid: UInt64) -> ResultCode {
        let at = r.x8 == 490 || r.x8 == 491 || r.x8 == 540
        let entry: Node
        if r.x8 == 35 || r.x8 == 123 || r.x8 == 124 {
            guard !pathOnly(fd), let opened = node(fd) else { return .error(9) }
            entry = opened
        } else {
            let flags = at ? UInt32(truncatingIfNeeded: r.x8 == 491 ? r.x4 : r.x3) : 0
            guard flags & ~0x6200 == 0 else { return .error(22) }
            let follow = flags & 0x200 == 0 && r.x8 != 254 && r.x8 != 274 && r.x8 != 391
            switch lookup(at ? r.x1 : r.x0, at: at ? fd : -100, allowEmpty: flags & 0x4000 != 0,
                          uid: uid, follow: follow, beneath: flags & 0x2000 != 0) {
            case .missing: return .error(2)
            case .error(let error): return .error(error)
            case .found(let found): entry = found
            }
        }

        #if MAC_BIBA
        guard groups.biba.effective.dominates(entry.biba) else { return .error(13) }
        #endif
        let value = at ? r.x2 : r.x1
        #if NETWORK
        if case .inet = entry { return .error(22) }
        #if INTERFACES
        if case .control = entry { return .error(22) }
        #endif
        #endif
        #if NETWORK && LOCAL_SOCKETS
        if case .local(let index, _, _) = entry {
            guard r.x8 == 124 else { return .error(22) }
            return Table.access { $0.local.setBindMode(index, value) }
        }
        #endif
        if case .channel = entry { return .error(22) }
        if case .revoked = entry { return .error(9) }
        if case .shm(let i) = entry {
            return PosixSHM.access { $0.change(i, r, uid: uid, groups: groups) }
        }
        if case .mq(let i) = entry {
            return PosixMQ.access { $0.change(i, r, uid: uid, groups: groups) }
        }
        if case .ksem(let i) = entry {
            return Table.access { $0.semaphores.change(i, r, uid: uid, groups: groups) }
        }
        if r.x8 == 34 || r.x8 == 35 || r.x8 == 391 || r.x8 == 540 {
            // FreeBSD setfflags requires privilege on devices. devfs
            // accepts clearing flags but does not store nonzero flags.
            if value == UInt64.max { return .error(45) }
            if entry.device {
                guard uid == 0 else { return .error(1) }
                return value == 0 ? .value(0) : .error(22)
            }
            guard let i = entry.temporaryIndex, !entry.mountReadOnly else { return .error(30) }
            #if PACKAGES
            if entry.mount == 4 && Self.dataFailed { return .error(30) }
            #endif
            guard uid == 0 || entry.permissions?.uid == uid else { return .error(1) }
            guard value & ~TemporaryFile.userFlagMask == 0 else { return .error(45) }
            Table.edit(i) { volume in
                volume[i].userFlags = UInt16(value)
                // Table.edit timestamps volatile inodes. A flag change on
                // a package file also updates ctime, never mtime.
                if Table.onDisk(i), let now = FileTime.now { volume[i].times.changed = now }
            }
            Table.access { $0.report(i, Inotify.attrib) }
            return .value(0)
        }

        #if PACKAGES
        if entry.mount == 4 && Self.dataFailed { return .error(30) }
        #endif
        if entry.mountReadOnly { return .error(30) }
        var current = entry.permissions
        #if NATIVE_DISK
        if let i = entry.baseIndex, let file = NativeFiles.stat(i) {
            guard NativeFiles.editable(i, directory: entry.directory != nil, metadataOnly: true) else { return .error(30) }
            current = FilePermissions(uid: file.uid, gid: file.gid, mode: file.mode & 0o1777)
        }
        #endif
        guard var attributes = current else {
            // Fixed devfs entries belong to root. A non-owner fails the
            // ownership check before attempting a change to their metadata.
            return .error(entry.device && uid != 0 ? 1 : 30)
        }
        if r.x8 == 16 || r.x8 == 123 || r.x8 == 254 || r.x8 == 491 {
            let result = attributes.chown(value, at ? r.x3 : r.x2, user: uid, groups: groups)
            if case .error = result { return result }
        } else {
            guard uid == 0 || uid == attributes.uid else { return .error(1) }
            if uid != 0 && entry.directory == nil && value & 0o1000 != 0 {
                return .error(79) // EFTYPE, PRIV_VFS_STICKYFILE
            }
            // Persistent non-directories only store the low nine bits.
            let sticky = entry.directory != nil || entry.temporaryIndex.map { !Table.onDisk($0) } == true
            let mask: UInt64 = entry.device ? 0o7777 : sticky ? 0o1777 : 0o777
            attributes.mode = value & mask
        }
        #if NATIVE_DISK
        if let i = entry.baseIndex, NativeFiles.owns(i) {
            return NativeFiles.attributes(i, attributes) ? .value(0) : .error(5)
        }
        #endif
        if let i = entry.temporaryIndex {
            #if PACKAGES && XFCE
            if Table.withVolume({ files in
                let file = files[i]
                guard DataVolume.accountParent(file.parent) else { return false }
                let leaf = file.name.bytes.span.extracting(0..<file.name.count)
                return (DataVolume.Account(leaf, temporary: false) ??
                        DataVolume.Account(leaf, temporary: true))?.accepts(attributes) == false
            }) { return .error(1) }
            #endif
            #if PACKAGES
            if Table.onDisk(i), let e = Table.access({ table -> UInt64? in
                guard table.disk.accounting else { return nil }
                if table.disk.quotaFile(i) { return 16 }
                let old = table.volume[i].attributes
                guard old.uid != attributes.uid || old.gid != attributes.gid else { return nil }
                var changes = DataQuota.Changes(repeating: nil)
                if let e = table.prepare(&changes, owner: attributes, blocks: DataQuota.blocks(table.volume[i].size),
                                         inodes: 1, uid: uid, excluding: old) { return e }
                table.refund(i, excluding: attributes)
                table.publish(changes)
                return nil
            }) { return .error(e) }
            #endif
            Table.edit(i) { $0[i].attributes = attributes }
            Table.access { $0.report(i, Inotify.attrib) }
        } else if let i = entry.watchIndex, i < 0 {
            Table.access {
                $0.roots[-i - 1] = attributes
                $0.report(i, Inotify.attrib)
            }
        } else {
            Table.access { $0.terminal = attributes }
        }
        return .value(0)
    }

    private static func fileWord(_ bytes: Span<UInt8>, _ offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(bytes[offset + i]) << (8 * i) }
        return value
    }

    // FreeBSD copy_file_range(2). A non-NULL off_t pointer replaces
    // only that side's shared open-file offset for this operation.
    private mutating func copyRange(_ r: UserFrame, input: Int, uid: UInt64) -> ResultCode {
        func offset(_ address: UInt64) -> UInt64? {
            address == 0 ? 0 : UserSpace.read(address, 8) { Self.fileWord($0, 0) }
        }
        guard let inOffset = offset(r.x1), let outOffset = offset(r.x3) else { return .error(14) }
        let flags = UInt32(truncatingIfNeeded: r.x5)
        guard flags & ~0x0080_0000 == 0 else { return .error(22) }
        guard input >= 0, input < descriptors.count, let src = descriptors[input],
              let reader = Table.file(src.slot), reader.readable else { return .error(9) }
        if reader.node.mount == 5 { return .error(22) }
        let output = Int(Int32(truncatingIfNeeded: r.x2))
        guard output >= 0, output < descriptors.count, let dst = descriptors[output],
              let writer = Table.file(dst.slot), writer.flags & 3 != 0 else { return .error(9) }
        if writer.node.mount == 5 { return .error(22) }
        if r.x1 == 0 && r.x3 == 0 && src.slot == dst.slot { return .error(22) }
        if writer.flags & 8 != 0 { return .error(9) } // O_APPEND
        let from = r.x1 == 0 ? UInt64(reader.offset) : inOffset
        let to = r.x3 == 0 ? UInt64(writer.offset) : outOffset
        let length = min(r.x4, UInt64(Int.max))
        var copied: UInt64 = 0
        if length > 0 {
            guard from <= Int.max, to <= Int.max else { return .error(22) }
            if reader.node == writer.node && max(from, to) - min(from, to) < length {
                return .error(22) // Same vnode with overlapping requested ranges.
            }
            if reader.node.directory != nil || writer.node.directory != nil { return .error(21) }
            guard reader.node.mode & 0o170000 == 0o100000, writer.fifo == nil,
                  case .temporary(let index) = writer.node else { return .error(22) }
            let limit = min(length, UInt64(Int.max) - max(from, to))
            if limit > 0 && flags != 0 { return .error(45) } // COPY_FILE_RANGE_CLONE
            let size = reader.node.size
            if limit > 0 && from < size {
                let capacity = UInt64(Table.capacity(index))
                guard to < capacity else { return .error(27) }
                guard fileSize.permits(to + 1) else { return .error(27) }
                copied = min(min(limit, size - from), min(capacity - to, fileSize.bytes - to))
                if let e = Self.copyBytes(reader.node, at: Int(from), to: index,
                                          offset: Int(to), length: Int(copied), uid: uid) { return .error(e) }
                #if STORAGE
                guard Table.access({ $0.commitPending() }) else { return .error(5) }
                #endif
                reader.node.accessed()
                if let i = reader.node.watchIndex { Table.access { $0.report(i, Inotify.access) } }
            }
        }
        Table.access { table in
            if r.x1 == 0 { table.files[src.slot]?.offset += Int(copied) }
            if r.x3 == 0 { table.files[dst.slot]?.offset += Int(copied) }
        }
        if r.x1 != 0 && !UserSpace.write(r.x1, 8, { $0.put(0, from + copied) }) { return .error(14) }
        if r.x3 != 0 && !UserSpace.write(r.x3, 8, { $0.put(0, to + copied) }) { return .error(14) }
        return .value(copied)
    }

    // End each source borrow before writing. Both operands can occupy the
    // same filesystem table, even different portions of the same file.
    private static func copyBytes(_ source: Node, at start: Int, to index: Int,
                                  offset: Int, length: Int, uid: UInt64) -> UInt64? {
        #if PACKAGES && XFCE
        var buffer = InlineArray<65536, UInt8>(repeating: 0)
        #else
        var buffer = InlineArray<4096, UInt8>(repeating: 0)
        #endif
        var done = 0
        while done < length {
            let count = min(length - done, buffer.count)
            let read = source.window(at: start + done, count: count) { bytes in
                for i in 0..<bytes.count { buffer[i] = bytes[i] }
                return .value(UInt64(bytes.count))
            }
            guard case .value(let n) = read, n > 0 else { return 5 }
            if case .error(let e) = Table.write(index, buffer.span.extracting(0..<Int(n)), at: offset + done, uid: uid) {
                return e
            }
            done += Int(n)
        }
        return nil
    }

    private mutating func fileAdvice(_ fd: Int, _ r: UserFrame, uid: UInt64) -> ResultCode {
        let allocating = r.x8 == 530
        let offset = r.x1, length = r.x2
        guard offset <= Int.max, length <= Int.max else { return .error(22) }
        if allocating {
            guard length != 0 else { return .error(22) }
            guard offset + length <= Int.max else { return .error(27) }
        } else {
            guard offset + length <= Int.max, UInt32(truncatingIfNeeded: r.x3) <= 5 else { return .error(22) }
        }
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
              let file = Table.file(handle.slot) else { return .error(9) }
        if file.pathOnly || (file.stream && !file.node.device) { return .error(29) }
        if allocating && file.flags & 3 == 0 { return .error(9) }
        guard file.node.mode & 0o170000 == 0o100000 else { return .error(19) }
        // Advisory cache hints need no synchronous I/O.
        if !allocating { return .value(0) }
        // Shared memory eagerly backs every page up to its current EOF.
        // Extending through truncate preserves grow seals and zero filling.
        if case .shm(let i) = file.node {
            return PosixSHM.access { bank in
                let end = offset + length
                return end <= bank.length(i) ? .value(0) : bank.truncate(i, length: end)
            }
        }
        guard case .temporary(let index) = file.node else { return .error(30) }
        if offset + length <= file.node.size { return .value(0) }
        guard fileSize.permits(offset + length) else { return .error(27) }
        return Table.resize(index, offset + length, uid: uid)
    }

    private func spaceControl(_ fd: Int, _ r: UserFrame) -> ResultCode {
        // sys/sys/fcntl.h: struct spacectl_range { off_t r_offset, r_len; }
        guard let (offset, length) = UserSpace.read(r.x2, 16, { bytes in
            (Self.fileWord(bytes, 0), Self.fileWord(bytes, 8))
        }) else { return .error(14) }
        func finish(_ result: ResultCode, _ start: UInt64, _ remaining: UInt64) -> ResultCode {
            if r.x4 != 0 && !UserSpace.write(r.x4, 16, { bytes in
                bytes.put(0, start)
                bytes.put(8, remaining)
            }), case .value = result { return .error(14) }
            return result
        }
        guard UInt32(truncatingIfNeeded: r.x1) == 1, UInt32(truncatingIfNeeded: r.x3) == 0,
              offset <= Int.max, length > 0, length <= UInt64(Int.max) - offset else {
            return finish(.error(22), offset, length)
        }
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
              let file = Table.file(handle.slot), file.flags & 3 != 0 else {
            return finish(.error(9), offset, length)
        }
        guard file.fifo == nil, case .temporary(let index) = file.node else {
            return finish(.error(file.stream && !file.node.device ? 29 : 19), offset, length)
        }
        #if PACKAGES
        if Table.onDisk(index) && Self.dataFailed { return finish(.error(5), offset, length) }
        #endif
        #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
        if Table.access({ $0.fatIndex(index) != nil }) { return finish(.error(45), offset, length) }
        #endif
        // Match the VFS fallback for media with fixed allocation. Zero
        // existing bytes in the range, never extend or shrink the file.
        let end = min(file.node.size, offset + length)
        if offset < end {
            #if PACKAGES && XFCE
            if Table.access({ $0.direct(index, Int(end)) }) {
                let zero = InlineArray<65536, UInt8>(repeating: 0)
                var at = Int(offset)
                while at < end {
                    let count = min(zero.count, Int(end) - at)
                    if case .error(let e) = Table.write(index, zero.span.extracting(0..<count), at: at) {
                        return finish(.error(e), UInt64(at), offset + length - UInt64(at))
                    }
                    at += count
                }
                return finish(.value(0), end, 0)
            }
            guard Table.access({ $0.ensureResident(index) }) else { return finish(.error(5), offset, length) }
            #endif
            Table.access { table in
                table.changed(index, payload: true)
                #if NATIVE_DISK && !STORAGE
                let zeros = InlineArray<4096, UInt8>(repeating: 0)
                var at = Int(offset)
                while at < end {
                    let n = min(Int(end) - at, zeros.count)
                    table.storeTemporary(index, zeros.span.extracting(0..<n), at: at)
                    at += n
                }
                #else
                let base = table.payloadOffset(index)
                #if PACKAGES && XFCE
                table.invalidate(index, Int(offset)..<Int(end))
                table.bytes.clear((base + Int(offset))..<(base + Int(end)))
                #else
                for i in Int(offset)..<Int(end) { table.bytes[base + i] = 0 }
                #endif
                #endif
                table.modified(index)
            }
        }
        return finish(.value(0), max(offset, end), 0)
    }

    // FreeBSD 15.2 vfs_syscalls.c getutimes/getutimens/setutimes. Each
    // timeval or timespec occupies two LP64 words on both supported CPUs.
    private func setTimes(_ r: UserFrame, fd: Int, uid: UInt64) -> ResultCode {
        let at = r.x8 == 494 || r.x8 == 547
        let descriptor = r.x8 == 206 || r.x8 == 546
        let flags = r.x8 == 547 ? r.x3 & 0xffff_ffff : 0
        guard flags & ~0x6200 == 0 else { return .error(22) }
        let pointer = at ? r.x2 : r.x1
        let now = UInt64.max, omit = now - 1 // UTIME_NOW and UTIME_OMIT
        var access = FileTime(nanos: now), modified = access
        if pointer != 0 {
            guard let pair = UserSpace.read(pointer, 32, { bytes in
                func word(_ start: Int) -> UInt64 {
                    var value: UInt64 = 0
                    for j in 0..<8 { value |= UInt64(bytes[start + j]) << (8 * j) }
                    return value
                }
                return (FileTime(seconds: word(0), nanos: word(8)),
                        FileTime(seconds: word(16), nanos: word(24)))
            }) else { return .error(14) }
            (access, modified) = pair
            if r.x8 == 546 || r.x8 == 547 {
                guard access.nanos < 1_000_000_000 || access.nanos >= omit,
                      modified.nanos < 1_000_000_000 || modified.nanos >= omit else { return .error(22) }
            } else {
                guard access.nanos < 1_000_000, modified.nanos < 1_000_000 else { return .error(22) }
                access.nanos *= 1000
                modified.nanos *= 1000
            }
        }

        let skip = access.nanos == omit && modified.nanos == omit
        let entry: Node
        if descriptor {
            if skip { return .value(0) } // futimens exits before getvnode
            guard !pathOnly(fd), let opened = node(fd) else { return .error(9) }
            entry = opened
        } else {
            let follow = r.x8 != 276 && flags & 0x200 == 0
            switch lookup(at ? r.x1 : r.x0, at: at ? fd : -100, allowEmpty: flags & 0x4000 != 0,
                          uid: uid, follow: follow, beneath: flags & 0x2000 != 0) {
            case .error(let error): return .error(error)
            case .missing: return .error(2)
            case .found(let file): entry = file
            }
            if skip { return .value(0) } // utimensat still checks path traversal
        }
        #if MAC_BIBA
        guard groups.biba.effective.dominates(entry.biba) else { return .error(13) }
        #endif
        if entry.mountReadOnly { return .error(30) }
        if entry.mount == 5 { return .error(22) }
        #if STORAGE
        if entry.mount == 4 && Self.dataFailed { return .error(30) }
        #endif
        var owner = entry.permissions?.uid
        #if NATIVE_DISK
        if entry.mount == 1 {
            guard let i = entry.baseIndex, let file = NativeFiles.stat(i),
                  NativeFiles.editable(i, directory: entry.directory != nil, metadataOnly: true) else { return .error(30) }
            owner = file.uid
        }
        #else
        if entry.mount == 1 { return .error(30) }
        #endif
        if uid != 0 && uid != owner {
            guard access.nanos == now && modified.nanos == now else { return .error(1) }
            if let error = entry.access(2, uid: uid, groups: groups) { return .error(error) }
        }
        guard let stamp = FileTime.now else { return .error(5) }
        if access.nanos == now { access = stamp }
        if modified.nanos == now { modified = stamp }
        #if NATIVE_DISK
        if entry.mount == 1, let i = entry.baseIndex {
            // FreeBSD's VNOVAL seconds sentinel, like UTIME_OMIT, preserves
            // the existing on-disk value including its nanoseconds.
            let a = access.nanos == omit || access.seconds == .max ? nil : access
            let m = modified.nanos == omit || modified.seconds == .max ? nil : modified
            if a == nil && m == nil { return .value(0) }
            return NativeFiles.setTimes(i, access: a, modified: m, now: stamp) ? .value(0) : .error(5)
        }
        #endif
        // Data v1 has no timestamp fields.
        guard let i = entry.temporaryIndex else { return .error(45) }
        #if !PACKAGES
        guard !Table.onDisk(i) else { return .error(45) }
        #endif
        Table.edit(i) { volume in
            // A seconds field of -1 is the kernel's VNOVAL sentinel.
            if access.nanos != omit && access.seconds != .max { volume[i].times.access = access }
            if modified.nanos != omit && modified.seconds != .max {
                volume[i].times.modified = modified
                if modified.before(volume[i].times.birth) { volume[i].times.birth = modified }
            }
            volume[i].times.changed = stamp
        }
        Table.access { $0.report(i, Inotify.attrib) }
        return .value(0)
    }

    mutating func call(_ r: UserFrame, uid: UInt64 = 0, mayYield: Bool = false) -> ResultCode? {
        let result = perform(r, uid: uid, mayYield: mayYield)
        #if STORAGE
        // Commit only after all file-table and userspace borrows have ended.
        if !Table.access({ $0.commitPending() }) { return r.x8 == 530 ? .value(5) : .error(5) }
        #endif
        return result
    }

    // Revoke every open description, including aliases in other processes.
    // Keep the descriptor numbers and file status flags, but sever the link
    // to the live device. A later close must not touch a reopened terminal.
    private func revoke(_ path: UInt64, uid: UInt64) -> ResultCode {
        let device: Node
        switch lookup(path, uid: uid) {
        case .error(let error): return .error(error)
        case .missing: return .error(2)
        case .found(let node): device = node
        }
        guard device.device else { return .error(22) }
        guard uid == 0 || uid == device.permissions?.uid else { return .error(1) }
        let tty: Bool
        switch device {
        case .console, .pty(_, false): tty = true
        case .null, .random, .zero: tty = false
        default: return .error(45)
        }
        return Table.access { table in
            var found = false
            for i in 0..<table.files.count where table.files[i]?.node == device {
                if !found {
                    if case .pty(let index, false) = device {
                        guard Pseudoterminal.revoke(index) else { return .error(35) }
                    }
                    if device == .console {
                        guard table.serialGeneration < .max else { return .error(35) }
                        table.serialGeneration += 1
                        table.resizedGroup = nil
                        table.serialSize = 24 | (80 << 16)
                    }
                    found = true
                }
                table.files[i]?.node = .revoked(tty: tty)
            }
            return .value(0)
        }
    }

    #if NATIVE_DISK && hasFeature(Embedded)
    func nativeMapping(_ number: UInt64) -> (index: Int, readable: Bool, writable: Bool)? {
        guard number < descriptors.count, let handle = descriptors[Int(number)],
              let file = Table.file(handle.slot), case .base(let i) = file.node,
              NativeFiles.owns(i), file.node.mode & 0o170000 == 0o100000 else { return nil }
        #if !XFCE
        // A detached file is an immutable snapshot. MAP_SHARED must
        // never fault pages from a reused disk inode or the new pathname.
        if NativeFiles.retired(i) { return nil }
        #endif
        let writable = file.flags & 3 == 2 && handle.capability.allows(30) && NativeFiles.editable(i, directory: false)
        return (i, file.readable, writable)
    }
    #endif

    func sharedMemory(_ number: UInt64) -> (index: Int, writable: Bool)? {
        guard number < descriptors.count, let handle = descriptors[Int(number)],
              let file = Table.file(handle.slot), case .shm(let i) = file.node else { return nil }
        // Like a read-only open, a descriptor limited to CAP_MMAP_R
        // cannot grant write permission to this shared mapping later.
        return (i, file.flags & 3 == 2 && handle.capability.allows(30)) // CAP_MMAP_W
    }

    private mutating func perform(_ r: UserFrame, uid: UInt64, mayYield: Bool) -> ResultCode? {
        if let slot = waitingFIFO, r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121,
           let file = Table.file(slot), let fifo = file.fifo {
            return transferFIFO(fifo, slot, file.flags, r, mayYield: mayYield)
        }
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        #if NETWORK
        switch r.x8 {
        case 3, 4, 27...32, 54, 98, 104...106, 118, 120, 121, 133, 134, 471...474, 541:
            if fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
               let file = Table.file(handle.slot) {
                #if INTERFACES
                if case .control(let i, _, _) = file.node {
                    if r.x8 != 54 || r.x1 != 0x8004_667e {
                        return Interfaces.call(r, index: i, nonblocking: file.flags & 4 != 0)
                    }
                }
                if r.x8 == 54 && r.x1 & 0xff00 == 0x6900, case .inet = file.node {
                    return Interfaces.ioctl(r.x1, r.x2)
                }
                #endif
                if r.x8 != 54, case .inet(let i, _, _) = file.node {
                    if r.x8 == 30 || r.x8 == 541 || r.x8 == 471 {
                        let options = r.x8 != 541 ? (file.flags & 4 == 0 ? 0 : UInt64(0x2000_0000)) : r.x3 & 0xffff_ffff
                        guard options & ~0x7000_0000 == 0 else { return .error(22) }
                        // Check both capacities before removing an incoming connection.
                        var target: Int?
                        for n in 0..<descriptorLimit where descriptors[n] == nil { target = n; break }
                        guard let target else { return .error(24) }
                        guard let slot = Table.available() else { return .error(23) }
                        let result = Network.call(r, index: i, nonblocking: file.flags & 4 != 0)
                        guard case .value(let child) = result else { return result }
                        install(.inet(Int(child), uid: UInt32(truncatingIfNeeded: uid),
                                      gid: UInt32(truncatingIfNeeded: groups.effective)),
                                flags: Self.socketFlags(options), at: target, slot: slot)
                        inheritCapability(handle.capability, at: target)
                        return .value(UInt64(target))
                    }
                    return Network.call(r, index: i, nonblocking: file.flags & 4 != 0)
                }
                if r.x8 >= 471 && r.x8 <= 474 {
                    if case .channel(let index, _, _) = file.node, Pipes.socketInfo(index) != nil {
                        return .error(45)
                    }
                    return .error(38)
                }
            } else if r.x8 >= 471 && r.x8 <= 474 { return .error(9) }
        default: break
        }
        #endif
        switch r.x8 {
        #if NETWORK
        case 97: // socket
            let family = r.x0 & 0xffff_ffff
            let type = r.x1 & 0xffff_ffff
            let flags = Self.socketFlags(type)
            var available: Int?
            for i in 0..<descriptorLimit where descriptors[i] == nil { available = i; break }
            guard let available else { return .error(24) }
            guard let slot = Table.available() else { return .error(23) }
            #if INTERFACES
            if family == 1 || family == 38 {
                let opened = Interfaces.open(family: family, type: type & ~0x7000_0000,
                                             protocolNumber: r.x2 & 0xffff_ffff, uid: uid)
                guard case .value(let index) = opened else { return opened }
                install(.control(Int(index), uid: UInt32(truncatingIfNeeded: uid),
                                 gid: UInt32(truncatingIfNeeded: groups.effective)),
                        flags: flags, at: available, slot: slot)
                return .value(UInt64(available))
            }
            #endif
            guard family == 2 || family == 28 else { return .error(47) }
            let opened = Network.open(type: type & ~0x7000_0000, protocolNumber: r.x2 & 0xffff_ffff,
                                      uid: uid, ipv6: family == 28)
            guard case .value(let index) = opened else { return opened }
            install(.inet(Int(index), uid: UInt32(truncatingIfNeeded: uid), gid: UInt32(truncatingIfNeeded: groups.effective)),
                    flags: flags, at: available, slot: slot)
            return .value(UInt64(available))
        #endif
        case 482, 571: // FreeBSD 12 shm_open and shm_open2
            for available in 0..<descriptorLimit where descriptors[available] == nil {
                guard let slot = Table.available() else { return .error(23) }
                let opened = PosixSHM.access { $0.named(r, mask: mask, uid: uid, groups: groups) }
                guard case .value(let i) = opened else { return opened }
                let flags = UInt32(truncatingIfNeeded: r.x1) | (r.x8 == 482 ? Self.closeOnExec : 0)
                install(.shm(Int(i)), flags: flags, at: available, slot: slot, chargeUID: uid)
                return .value(UInt64(available))
            }
            return .error(24)
        case 483, 572: return PosixSHM.access { $0.named(r, mask: mask, uid: uid, groups: groups) }
        case 131: return flock(fd, r.x1)
        case 209: return poll(r)
        case 5: return open(.path(r.x0, -100), flags: UInt32(truncatingIfNeeded: r.x1), mode: r.x2,
                            uid: uid, mayYield: mayYield)
        case 499:
            let parent = hasLimits && fd >= 0 && fd < descriptors.count ? descriptors[fd]?.capability : nil
            let limited = parent?.restricted == true && UserSpace.read(r.x1, 1, { $0[0] != 47 }) == true
            let result = open(.path(r.x1, fd), flags: UInt32(truncatingIfNeeded: r.x2), mode: r.x3,
                              uid: uid, mayYield: mayYield && !limited)
            if limited, let parent, case .value(let number) = result {
                inheritCapability(parent, at: Int(number))
            } else if limited, case .error(35) = result {
                // A blocked FIFO open would outlive the dirfd and its rights.
                return .error(45)
            }
            return result
        case 160, 161, 564: return getHandle(r, uid: uid)
        case 298: return open(.handle(r.x0), flags: UInt32(truncatingIfNeeded: r.x1),
                              mode: 0, uid: uid, mayYield: mayYield)
        case 553, 567:
            if r.x8 == 567 {
                guard uid == 0 else { return .error(1) }
                guard r.x2 <= Int.max else { return .error(22) }
            }
            switch handleLookup(r.x0, uid: uid) {
            case .found(let entry):
                #if MAC_BIBA
                guard entry.biba.dominates(groups.biba.effective) else { return .error(13) }
                #endif
                return r.x8 == 553 ? entry.stat(r.x1) : entry.readlink(r.x1, r.x2)
            case .error(let error): return .error(error)
            case .missing: return .error(70)
            }
        case 504: // posix_openpt
            let flags = UInt32(truncatingIfNeeded: r.x0)
            guard flags & 3 == 2, flags & ~0x108006 == 0 else { return .error(22) }
            for i in 0..<descriptorLimit where descriptors[i] == nil {
                guard let slot = Table.available() else { return .error(23) }
                guard let index = Pseudoterminal.allocate(uid: uid) else { return .error(35) }
                install(.pty(index, master: true), flags: flags, at: i, slot: slot, chargeUID: uid)
                return .value(UInt64(i))
            }
            return .error(24)
        case 148, 355: return filesystemControl(r, uid: uid)
        case 205: return undelete(r.x0, uid: uid)
        case 347...354, 425...428:
            return accessList(r, fd: fd, uid: uid)
        case 356...358, 371...373, 412...414, 437...439:
            return extendedAttribute(r, fd: fd, uid: uid)
        case 577: return specialDescriptor(r, uid: uid)
        case 585: return newTimer(r, uid: uid)
        case 586, 587: return timerControl(fd, r)
        case 593, 594: return watch(r, fd: fd, uid: uid)
        case 362: return newQueue(0, uid: uid)
        case 583: return newQueue(r.x0 & 0xffff_ffff, uid: uid)
        case 135: return socketpair(r, uid: uid)
        case 542: return pair(r.x0, flags: UInt32(truncatingIfNeeded: r.x1), uid: uid, socket: false)
        case 30, 98, 104, 106, 541:
            // Internet sockets and named local endpoints were handled above.
            guard let entry = node(fd) else { return .error(9) }
            return .error(entry.mode & 0o170000 == 0o140000 ? 45 : 38)
        case 27, 28, 29, 31, 32, 105, 118, 133, 134:
            guard let entry = node(fd) else { return .error(9) }
            guard case .channel(let i, _, _) = entry, let socket = Pipes.socketInfo(i) else { return .error(38) }
            if Pipes.Timeouts.handles(r) { return Pipes.withTimeouts(i) { $0.option(r) } }
            switch r.x8 {
            case 27, 28:
                guard socket.seqpacket || socket.datagram else { return .error(45) }
                let waitAll = r.x8 == 27 && r.x2 & 0x40 != 0 && shouldBlock(r)
                return Self.packetMessage(i, r, datagram: socket.datagram, waitAll: waitAll)
            case 31, 32:
                if r.x8 == 31 && !socket.connected { return .error(57) }
                guard let size = Self.pairNameSize(r.x2), Self.pairName(r.x1, size, r.x2, full: true)
                    else { return .error(14) }
                return .value(0)
            case 29, 133: // recvfrom, sendto on an already connected pair
                let flags = UInt32(truncatingIfNeeded: r.x3)
                let receiving = r.x8 == 29
                if receiving && socket.datagram {
                    guard flags & ~0x92 == 0 else { return .error(45) }
                    let size = r.x4 == 0 ? 0 : Self.pairNameSize(r.x5)
                    guard let size else { return .error(14) }
                    let hasSource = Pipes.recordEnd(i) != nil
                    let result = Pipes.read(i, r.x1, r.x2, peek: flags & 2 != 0, truncate: flags & 16 != 0)
                    if case .value = result, r.x4 != 0,
                       !Self.pairName(r.x4, hasSource ? size : 0, r.x5) { return .error(14) }
                    return result
                }
                let allowed: UInt32 = socket.seqpacket || socket.datagram ?
                    (receiving ? (socket.seqpacket ? 0xd2 : 0x92) : 0x20088) : (receiving ? 0x82 : 0x80)
                guard flags & ~allowed == 0, r.x4 == 0 else { return .error(45) }
                if receiving {
                    if flags & 0x40 != 0 && shouldBlock(r) && Pipes.waitForRecord(i, bytes: r.x2) { return .error(35) }
                    return Pipes.read(i, r.x1, r.x2, peek: flags & 2 != 0)
                }
                return Pipes.write(i, r.x1, r.x2, eor: flags & 8 != 0)
            case 105 where r.x1 & 0xffff_ffff == 0xffff:
                // Stream socketpairs also exist in profiles without the
                // local pathname socket service. Duplicates share a queue.
                let option = r.x2 & 0xffff_ffff
                guard !socket.datagram,
                      option == 0x1001 || option == 0x1002 else { return .error(42) }
                guard r.x4 & 0xffff_ffff == 4 else { return .error(22) }
                guard let size = UserSpace.read(r.x3, 4, { bytes -> UInt64 in
                    var n: UInt64 = 0
                    for j in 0..<4 { n |= UInt64(bytes[j]) << (8 * j) }
                    return n
                }) else { return .error(14) }
                guard size > 0 && size <= Int32.max else { return .error(22) }
                guard size <= Pipes.maxStreamBuffer else { return .error(55) }
                if option == 0x1001 { Pipes.sendLimit(i, size) }
                else { Pipes.receiveLimit(i, size) }
                return .value(0)
            case 118 where r.x1 & 0xffff_ffff == 0xffff:
                let value: UInt64
                switch r.x2 & 0xffff_ffff {
                case 0x1001: value = socket.capacity // SO_SNDBUF
                case 0x1002: value = socket.receive // SO_RCVBUF
                case 0x1007: value = Pipes.takeError(i) // SO_ERROR
                case 0x1008: value = socket.seqpacket ? 5 : socket.datagram ? 2 : 1 // SO_TYPE
                case 0x1016: value = 0 // SO_PROTOCOL
                case 0x1019: value = 1 // SO_DOMAIN
                default: return .error(42)
                }
                guard let size = UserSpace.read(r.x4, 4, { bytes in
                    var n: UInt64 = 0
                    for i in 0..<4 { n |= UInt64(bytes[i]) << (8 * i) }
                    return min(n, 4)
                }) else { return .error(14) }
                if size != 0 && !UserSpace.write(r.x3, size, { $0.put(0, value, width: Int(size)) }) {
                    return .error(14)
                }
                return UserSpace.write(r.x4, 4) { $0.put(0, size, width: 4) } ? .value(0) : .error(14)
            case 134: return Pipes.shutdown(i, UInt32(truncatingIfNeeded: r.x1))
            default: return .error(42) // unsupported socket option
            }
        case 191, 192, 513: // pathconf, fpathconf, lpathconf
            let entry: Node
            if r.x8 == 192 {
                guard let file = node(fd) else { return .error(9) }
                entry = file
            } else {
                switch lookup(r.x0, uid: uid, follow: r.x8 != 513) {
                case .error(let e): return .error(e)
                case .missing: return .error(2)
                case .found(let file): entry = file
                }
            }
            switch r.x1 {
            case 1: return .value(entry.mount == 3 ? UInt64(Int32.max) : 65500) // LINK_MAX
            case 4: return .value(255)  // NAME_MAX
            case 5: return .value(1024) // PATH_MAX
            case 8: return .value(1)    // NO_TRUNC
            case 59: return .value(entry.mount == 3 ? 1 : 0) // ACL_EXTENDED
            case 60: return .value(entry.mount == 3 ? FileACL.maximum : 3) // ACL_PATH_MAX
            case 64: return .value(0) // no NFSv4 ACLs
            default: return .error(22)
            }
        case 138, 206, 276, 494, 546, 547: return setTimes(r, fd: fd, uid: uid)
        case 57: return symlink(r.x0, path: r.x1, at: -100, uid: uid)
        case 502: return symlink(r.x0, path: r.x2, at: Int(Int32(truncatingIfNeeded: r.x1)), uid: uid)
        case 132, 497, 559: // mkfifo, mkfifoat, mknodat
            let at = r.x8 != 132
            let mode = at ? r.x2 : r.x1
            if r.x8 == 559 {
                switch mode & 0o170000 {
                case 0o010000 where r.x3 == 0: break
                case 0o160000:
                    guard uid == 0 else { return .error(1) } // PRIV_VFS_MKNOD_WHT
                case 0o020000, 0o060000:
                    guard uid == 0 else { return .error(1) } // PRIV_VFS_MKNOD_DEV
                    guard r.x3 != UInt64.max else { return .error(22) }
                default: return .error(22)
                }
            }
            switch lookup(at ? r.x1 : r.x0, at: at ? fd : -100, uid: uid, follow: false) {
            case .found: return .error(17)
            case .error(let error): return .error(error)
            case .missing(let dir, let name, let whiteout):
                if let parent = dir.writableParent, Table.onDisk(parent) { return .error(45) }
                switch create(in: dir, name: name, mode: mode, uid: uid, directory: false, replacing: whiteout) {
                case .error(let error): return .error(error)
                case .found(.temporary(let index)):
                    Table.withVolume {
                        let type = r.x8 == 559 ? mode & 0o170000 : 0o010000
                        switch type {
                        case 0o160000: $0[index].isWhiteout = true
                        case 0o010000: $0[index].special = .fifo(nil, owner: 0)
                        default:
                            $0[index].special = .device(r.x3, type: UInt16(type))
                            $0[index].attributes.mode |= mode & 0o7000
                        }
                    }
                    return .value(0)
                default: return .error(5)
                }
            }
        case 136, 496: // mkdir, mkdirat
            let at = r.x8 == 496
            switch lookup(at ? r.x1 : r.x0, at: at ? fd : -100, uid: uid, mkdir: true) {
            case .found: return .error(17)
            case .error(let e): return .error(e)
            case .missing(let dir, let name, let whiteout):
                switch create(in: dir, name: name, mode: at ? r.x2 : r.x1, uid: uid, directory: true, replacing: whiteout) {
                case .error(let e): return .error(e)
                case .found: return .value(0)
                default: return .error(2)
                }
            }
        case 9, 495, 565, 566: return hardLink(r, fd: fd, uid: uid)
        case 128, 501, 602: // rename, renameat, renameat2
            let at = r.x8 != 128
            let flags = r.x8 == 602 ? UInt32(truncatingIfNeeded: r.x4) : 0
            guard flags <= 2 else { return .error(22) } // NOREPLACE and EXCHANGE are exclusive
            let toFD = Int(Int32(truncatingIfNeeded: r.x2))
            let source = lookup(at ? r.x1 : r.x0, at: at ? fd : -100, uid: uid, changingName: true)
            // The destination can be an absent name ending in slashes
            // when the object being moved supplies the directory.
            let directory: Bool
            if case .found(let node) = source { directory = node.directory != nil }
            else { directory = false }
            let target = lookup(at ? r.x3 : r.x1, at: at ? toFD : -100, uid: uid,
                                mkdir: directory, changingName: true)
            if at, hasLimits, case .found = target, let rights = capability(r.x2),
               !rights.allows(1 << 28), UserSpace.read(r.x3, 1, { $0[0] != 47 }) == true {
                return .error(93) // CAP_UNLINKAT when replacing a directory entry
            }
            return rename(source, target, uid: uid, flags: flags)
        case 60: // umask
            let previous = mask
            mask = r.x0 & 0o777
            return .value(previous)
        case 10, 137, 503, 568: // unlink, rmdir, unlinkat, funlinkat
            let at = r.x8 == 503 || r.x8 == 568
            let flags = at ? UInt32(truncatingIfNeeded: r.x8 == 568 ? r.x3 : r.x2) : 0
            guard flags & ~0x2800 == 0 else { return .error(22) }
            let directory = r.x8 == 137 || flags & 0x800 != 0
            let expected = r.x8 == 568 ? Int(Int32(truncatingIfNeeded: r.x2)) : -200 // FD_NONE
            var pinned: Node?
            if expected != -200 {
                guard let open = node(expected) else { return .error(9) }
                guard open.mount != 5 else { return .error(22) }
                pinned = open
            }
            switch lookup(at ? r.x1 : r.x0, at: at ? fd : -100, uid: uid,
                          changingName: true, beneath: flags & 0x2000 != 0) {
            case .missing: return .error(2)
            case .error(16): return .error(21) // slash-only DELETE has no leaf
            case .error(let e): return .error(e == 22 && !directory ? 1 : e)
            case .found(let entry):
                return remove(entry, directory: directory, pinned: pinned, uid: uid)
            }
        case 15, 16, 34, 35, 123, 124, 254, 274, 391, 490, 491, 540:
            return changeAttributes(r, fd: fd, uid: uid)
        case 479: // truncate
            switch lookup(r.x0, uid: uid) {
            case .missing: return .error(2)
            case .error(let e): return .error(e)
            case .found(let entry):
                if entry.directory != nil { return .error(21) }
                #if NATIVE_DISK
                if case .base(let i) = entry, NativeFiles.owns(i) {
                    if let e = entry.access(2, uid: uid, groups: groups, checkText: true) { return .error(e) }
                    guard r.x1 <= Int.max else { return .error(22) }
                    guard fileSize.permits(r.x1) else { return .error(27) }
                    return NativeFiles.truncate(i, size: r.x1) ? .value(0) : .error(5)
                }
                #endif
                guard let index = entry.temporaryIndex else { return .error(30) }
                #if NETWORK && LOCAL_SOCKETS
                if Table.withVolume({ $0[index].socket }) { return .error(22) }
                #endif
                if let e = entry.access(2, uid: uid, groups: groups, checkText: true) { return .error(e) }
                if r.x1 <= Int.max && entry.mode & 0o170000 == 0o100000 && !fileSize.permits(r.x1) {
                    return .error(27)
                }
                return Table.resize(index, r.x1, uid: uid)
            }
        case 56: return revoke(r.x0, uid: uid)
        case 551:
            guard let entry = node(fd) else { return .error(9) }
            #if MAC_BIBA
            if entry.mount != 5 && !entry.biba.dominates(groups.biba.effective) { return .error(13) }
            #endif
            return entry.stat(r.x1)
        case 12, 13, 33, 58, 61, 376, 489, 500, 552, 590: // chdir, chroot, access, readlink and *at
            let at = r.x8 == 489 || r.x8 == 500 || r.x8 == 552
            let flags = r.x8 == 489 || r.x8 == 552 ? UInt32(truncatingIfNeeded: r.x3) : 0
            let allowed: UInt32 = r.x8 == 489 ? 0x6300 : 0x6200
            guard flags & ~allowed == 0 else { return .error(22) }
            let result: Lookup
            if r.x8 == 13 || r.x8 == 590 {
                guard let entry = node(fd) else { return .error(9) }
                if r.x8 == 590 && entry.mount == 5 { return .error(22) }
                result = .found(entry)
            } else {
                let follow = r.x8 != 58 && r.x8 != 500 && flags & 0x200 == 0
                result = lookup(at ? r.x1 : r.x0, at: at ? fd : -100,
                                allowEmpty: flags & 0x4000 != 0 || r.x8 == 500,
                                uid: uid, follow: follow, beneath: flags & 0x2000 != 0)
            }
            switch result {
            case .missing: return .error(2)
            case .error(let e): return .error(e)
            case .found(let entry):
                #if MAC_BIBA
                if r.x8 == 552 || r.x8 == 58 || r.x8 == 500 {
                    guard entry.biba.dominates(groups.biba.effective) else { return .error(13) }
                }
                #endif
                switch r.x8 {
                case 61, 590: return changeRoot(entry, uid: uid)
                case 12, 13:
                    guard let dir = entry.directory else { return .error(20) }
                    if let e = entry.access(1, uid: uid, groups: groups) { return .error(e) }
                    setWorkingDirectory(dir)
                    return .value(0)
                case 552: return entry.stat(r.x2)
                case 58: return entry.readlink(r.x1, r.x2)
                case 500: return entry.readlink(r.x2, r.x3)
                default:
                    let mode = UInt32(truncatingIfNeeded: at ? r.x2 : r.x1)
                    if mode > 7 { return .error(22) }
                    if let e = entry.access(UInt64(mode), uid: uid, groups: groups, checkText: true) { return .error(e) }
                    return .value(0)
                }
            }
        case 326: return copyPath(cwd, address: r.x0, capacity: r.x1, short: 34)
        case 574: return realpath(r, fd: fd, uid: uid)
        case 569: return copyRange(r, input: fd, uid: uid)
        case 575: // close_range
            let first = Int(UInt32(truncatingIfNeeded: r.x0))
            let last = Int(UInt32(truncatingIfNeeded: r.x1))
            let flags = UInt32(truncatingIfNeeded: r.x2)
            guard first <= last, flags & ~12 == 0 else { return .error(22) }
            let end = min(last + 1, descriptors.count)
            guard first < end else { return .value(0) }
            for i in first..<end {
                if flags == 0 { close(i); continue }
                if flags & 4 != 0 { descriptors[i]?.closeOnExec = true }
                if flags & 8 != 0 { descriptors[i]?.closeOnFork = true }
            }
            return .value(0)
        case 530, 531: // posix_fallocate, posix_fadvise
            // kern_posix_error returns the errno as a successful result.
            switch fileAdvice(fd, r, uid: uid) {
            case .error(let code): return .value(code)
            case .value(let value): return .value(value)
            }
        case 580: return spaceControl(fd, r)
        case 92 where Self.isDup3Command(r.x1):
            let flags = UInt32(truncatingIfNeeded: r.x1) >> 16
            guard flags & ~5 == 0 else { return .error(22) } // FD_CLOEXEC | FD_CLOFORK
            return duplicate(fd, Int(Int32(truncatingIfNeeded: r.x2)), fixed: true,
                             cloexec: flags & 1 != 0, clofork: flags & 4 != 0)
        case 3, 4, 6, 41, 54, 90, 92, 95, 120, 121, 289, 290, 475, 476, 478, 480, 550, 554:
            guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
                  let file = Table.file(handle.slot) else { return .error(9) }
            if let fifo = file.fifo, r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121 {
                return transferFIFO(fifo, handle.slot, file.flags, r, mayYield: mayYield)
            }
            if file.pathOnly {
                switch r.x8 {
                case 6, 41, 90: break
                case 92 where r.x1 != 4: break
                case 478: return .error(29) // ESPIPE
                case 480: return .error(22) // EINVAL
                default: return .error(9) // EBADF
                }
            }
            if file.flags & 0x40000 != 0 {
                switch r.x8 {
                case 3, 120, 289, 475, 554: return .error(9)
                default: break
                }
            }
            #if NATIVE_DISK && !XFCE && hasFeature(Embedded)
            if case .usbDisk(let index, let generation) = file.node,
               r.x8 != 6 && r.x8 != 41 && r.x8 != 90 && r.x8 != 92 {
                guard let disk = USBHost.media(index, generation: generation) else { return .error(6) }
                switch r.x8 {
                case 3, 4, 475, 476:
                    let writing = r.x8 == 4 || r.x8 == 476
                    guard writing ? file.flags & 3 != 0 : file.readable else { return .error(9) }
                    #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                    if writing && Table.access({ $0.busy(disk) }) { return .error(16) }
                    #endif
                    let offset = r.x8 >= 475 ? r.x3 : UInt64(file.offset)
                    let result = USBHost.transfer(disk, writing: writing, offset: offset,
                                                  address: r.x1, count: r.x2)
                    if case .value(let n) = result {
                        if r.x8 < 475 { Table.access { $0.files[handle.slot]?.offset = Int(offset + n) } }
                        if writing && file.flags & Self.syncFlags != 0 && !USBHost.sync(disk) { return .error(5) }
                    }
                    return result
                case 95, 550: return USBHost.sync(disk) ? .value(0) : .error(5)
                case 478:
                    let base: Int
                    switch r.x2 {
                    case 0: base = 0
                    case 1: base = file.offset
                    case 2: base = Int(disk.sectors * 512)
                    default: return .error(22)
                    }
                    let (next, overflow) = base.addingReportingOverflow(Int(truncatingIfNeeded: r.x1))
                    guard !overflow && next >= 0 else { return .error(22) }
                    Table.access { $0.files[handle.slot]?.offset = next }
                    return .value(UInt64(next))
                case 54:
                    switch r.x1 {
                    case 0x4004667a: // FIODTYPE, D_DISK
                        return UserSpace.write(r.x2, 4) { $0.put(0, 2, width: 4) } ? .value(0) : .error(14)
                    case 0x40046480: return UserSpace.write(r.x2, 4) { $0.put(0, 512, width: 4) } ? .value(0) : .error(14)
                    case 0x40086481: return UserSpace.write(r.x2, 8) { $0.put(0, disk.sectors * 512, width: 8) } ? .value(0) : .error(14)
                    case 0x20006487: return USBHost.sync(disk) ? .value(0) : .error(5)
                    default: return .error(25)
                    }
                default: return .error(45)
                }
            }
            #endif
            if case .memoryDevice = file.node {
                // No transfer (including positioned or vector I/O), seek,
                // truncation or ioctl. Node.contents provides no mmap data.
                switch r.x8 {
                case 6, 41, 90, 92: break
                case 54: return .error(25)
                default: return .error(6)
                }
            }
            if case .revoked(let tty) = file.node {
                switch r.x8 {
                case 3, 120:
                    guard file.flags & 3 != 1 else { return .error(9) }
                    return tty ? .value(0) : .error(6)
                case 4, 121: return .error(file.flags & 3 == 0 ? 9 : 6)
                case 54: return .error(25)
                default: break
                }
            }
            if case .notify(let index, _, _) = file.node {
                if r.x8 == 3 { return Table.access { $0.notify.queues[index].read(r.x1, r.x2) } }
                if r.x8 == 54 && r.x1 == 0x4004_667f {
                    return UserSpace.write(r.x2, 4) { $0.put(0, file.node.size, width: 4) } ? .value(0) : .error(14)
                }
            }
            if case .timer(let slot) = file.node {
                if r.x8 == 3 || r.x8 == 120 { return Self.timerRead(slot, r) }
                if r.x8 == 54 && r.x1 != 0x8004_667e { return .error(25) }
            }
            switch file.node {
            case .ksem, .jail, .process, .mq:
                switch r.x8 {
                case 3, 4, 120, 121: return .error(45)
                case 54: return .error(25)
                case 480: return .error(22)
                default: break
                }
            default: break
            }
            if case .event(let index, let semaphore) = file.node,
               r.x8 == 3 || r.x8 == 4 || r.x8 == 120 || r.x8 == 121 {
                return Self.eventIO(r, slot: index, semaphore: semaphore, count: file.counter)
            }
            switch r.x8 {
            case 4, 121, 290, 476: // write, writev, pwritev, pwrite
                guard file.flags & 3 != 0 else { return .error(9) }
                let positioned = r.x8 == 290 || r.x8 == 476
                if file.stream && positioned { return .error(29) }
                if case .pty(let i, let master) = file.node {
                    return Self.terminalIO(i, master: master, r)
                }
                if case .channel(let i, _, _) = file.node {
                    #if hasFeature(Embedded)
                    if r.x8 == 121 && mayYield && file.flags & 4 == 0 && Pipes.socketInfo(i) == nil {
                        var vectors = UserSpace.PipeVectors()
                        if let error = vectors.capture(r.x1, r.x2) { return .error(error) }
                        precondition(pendingVectors == nil)
                        pendingVectors = vectors
                        return Pipes.writev(i, vectors, written: 0)
                    }
                    #endif
                    return Self.channelIO(i, r)
                }
                if file.node == .random {
                    if r.x8 == 4 { return Self.feedRandom(r.x1, r.x2, 0) }
                    return Self.vectors(r, start: 0, Self.feedRandom)
                }
                if file.node == .null || file.node == .zero {
                    if r.x8 == 4 { return r.x2 <= Int.max ? .value(r.x2) : .error(22) }
                    return Self.vectors(r, start: 0) { _, length, _ in .value(length) }
                }
                #if GRAPHICS && FRAMEBUFFER
                // Like fbd(4), pixels are accessed via mmap, not write(2).
                if file.node == .framebuffer || file.node == .video || file.node == .mouse || file.node == .drm || file.node == .devctl { return .error(45) }
                #endif
                if file.node == .console { return nil } // UART output is handled by the platform
                var target = file
                if positioned {
                    guard r.x3 <= Int.max else { return .error(22) }
                    target.offset = Int(r.x3)
                }
                let (result, next) = Self.write(target, r, limit: &fileSize)
                #if NATIVE_DISK && hasFeature(Embedded)
                if file.node.mount == 1 && file.flags & Self.syncFlags != 0 &&
                    !NativeFiles.checkpoint() { return .error(5) }
                #endif
                #if STORAGE
                guard Table.access({ $0.commitPending() }) else { return .error(5) }
                #endif
                if !positioned { Table.access { $0.files[handle.slot]?.offset = next } }
                return result
            case 95, 550: // fsync, fdatasync
                #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                if let i = file.node.temporaryIndex, let k = Table.access({ $0.fatIndex(i) }) {
                    return Table.access { table in
                        table.ready(k) && USBHost.sync(table.fat[k]!.disk) ? .value(0) : .error(5)
                    }
                }
                #endif
                #if NATIVE_DISK
                #if hasFeature(Embedded)
                if file.node.mount == 1 && (!NativeFiles.writebackOK || !PosixSHM.syncNative(inode: file.node.inode)
                    || !NativeFiles.checkpoint()) { return .error(5) }
                #endif
                if file.node.mount == 1 && NativeFiles.active && !VirtioBlock.flushRoot() { return .error(5) }
                #endif
                // Persistent snapshots include data and metadata together.
                #if STORAGE
                if file.node.mount == 4 && !Self.sync() { return .error(5) }
                #endif
                return file.stream ? .error(22) : .value(0)
            case 480: // ftruncate
                if case .shm(let i) = file.node {
                    guard file.flags & 3 == 2 else { return .error(22) }
                    return PosixSHM.access { $0.truncate(i, length: r.x1) }
                }
                #if NATIVE_DISK
                if case .base(let i) = file.node, NativeFiles.owns(i) {
                    guard file.flags & 3 != 0 && r.x1 <= Int.max else { return .error(22) }
                    guard fileSize.permits(r.x1) else { return .error(27) }
                    return NativeFiles.truncate(i, size: r.x1) ? .value(0) : .error(5)
                }
                #endif
                guard let i = file.node.temporaryIndex, file.flags & 3 != 0 else { return .error(22) }
                if r.x1 <= Int.max && file.node.mode & 0o170000 == 0o100000 && !fileSize.permits(r.x1) {
                    return .error(27)
                }
                return Table.resize(i, r.x1, uid: uid)
            case 120, 289, 475: // readv, preadv, pread
                guard file.flags & 3 != 1 else { return .error(9) }
                if r.x8 == 120, file.node == .console {
                    let nonblocking = mayYield || file.flags & 4 != 0
                    return Self.vectors(r, start: 0) { address, length, offset in
                        line.read(address, length, nonblocking: nonblocking, continuing: offset != 0)
                    }
                }
                if r.x8 == 120, case .pty(let i, let master) = file.node {
                    return Self.terminalIO(i, master: master, r)
                }
                if r.x8 == 120, case .channel(let i, _, _) = file.node { return Self.channelIO(i, r) }
                guard !file.stream else { return .error(r.x8 == 120 ? 45 : 29) }
                guard r.x8 == 120 || r.x3 <= Int.max else { return .error(22) }
                var source = file
                if r.x8 != 120 { source.offset = Int(r.x3) }
                if r.x8 == 475 { return Self.read(source, into: r.x1, count: r.x2) }
                let result = Self.vectors(r, start: source.offset) { address, length, position in
                    source.offset = position
                    return Self.read(source, into: address, count: length)
                }
                if r.x8 == 120, case .value(let size) = result {
                    Table.access { $0.files[handle.slot]?.offset += Int(size) }
                }
                return result
            case 478: // lseek
                guard !file.stream else { return .error(29) }
                guard r.x2 <= 2 else { return .error(22) }
                guard let next = Self.seekOffset(file, r) else { return .error(22) }
                if case .shm = file.node, next > file.node.size { return .error(22) }
                Table.access { $0.files[handle.slot]?.offset = next }
                return .value(UInt64(next))
            case 54:
                if case .pty(let i, let master) = file.node, r.x1 != 0x8004_667e {
                    return Pseudoterminal.withPair(i) {
                        $0.ioctl(r.x1, r.x2, master: master, index: i, owner: line.session, controlling: &pty)
                    }
                }
                #if GRAPHICS && FRAMEBUFFER
                #if arch(arm64) && XFCE && !GOP
                if file.node == .drm && (r.x1 >> 8) & 255 == 0x64 {
                    guard uid == 0 else { return .error(13) }
                    return KMS.ioctl(r.x1, r.x2, slot: handle.slot, writable: file.flags & 3 == 2)
                }
                #endif
                if file.node == .framebuffer || file.node == .video || file.node == .mouse {
                    guard uid == 0 else { return .error(13) }
                    if r.x1 == 0x4004_667a { return Framebuffer.number(r.x2, file.node == .video ? 4 : 0) }
                    if r.x1 != 0x8004_667e {
                        if file.node == .framebuffer { return Framebuffer.ioctl(r.x1, r.x2) }
                        if file.node == .mouse { return Framebuffer.mouseIoctl(r.x1, r.x2) }
                        return Framebuffer.vtIoctl(r.x1, r.x2, slot: handle.slot, writable: file.flags & 3 != 0)
                    }
                }
                #endif
                if r.x1 == 0x4004_667a && file.node.device { // FIODTYPE
                    return UserSpace.write(r.x2, 4) {
                        $0.put(0, file.node == .console ? 4 : 0, width: 4)
                    } ? .value(0) : .error(14)
                }
                if r.x1 == 0x8004_667d && file.node == .null { // FIOASYNC
                    guard let enabled = UserSpace.read(r.x2, 4, { $0[0] | $0[1] | $0[2] | $0[3] != 0 })
                    else { return .error(14) }
                    // /dev/null never dispatches SIGIO. Clearing is a no-op.
                    return enabled ? .error(22) : .value(0)
                }
                if r.x1 == 0x8004_667e { // FIONBIO
                    guard let enabled = UserSpace.read(r.x2, 4, { $0[0] | $0[1] | $0[2] | $0[3] != 0 })
                    else { return .error(14) }
                    Table.access { $0.files[handle.slot]?.flags = (file.flags & ~4) | (enabled ? 4 : 0) }
                    return .value(0)
                }
                #if NETWORK
                if r.x1 == 0x4004_667f, case .inet(let i, _, _) = file.node {
                    return UserSpace.write(r.x2, 4) { $0.put(0, Network.count(i), width: 4) } ? .value(0) : .error(14)
                }
                #endif
                if r.x1 == 0x4004_667f, let fifo = file.fifo {
                    return UserSpace.write(r.x2, 4) { $0.put(0, Pipes.count(fifo.input), width: 4) } ? .value(0) : .error(14)
                }
                if r.x1 == 0x4004_667f, case .channel(let i, _, _) = file.node { // FIONREAD
                    return UserSpace.write(r.x2, 4) { $0.put(0, Pipes.count(i), width: 4) } ? .value(0) : .error(14)
                }
                guard file.node == .console else { return .error(25) }
                switch r.x1 {
                case 0x4004_741a: // TIOCGETD, FreeBSD TTYDISC
                    return UserSpace.write(r.x2, 4) { $0.put(0, 0, width: 4) } ? .value(0) : .error(14)
                case 0x4008_7468: // TIOCGWINSZ
                    let size = Table.access { $0.serialSize }
                    return UserSpace.write(r.x2, 8) { $0.put(0, size) } ? .value(0) : .error(14)
                case 0x8008_7467: // TIOCSWINSZ is shared across fork and exec
                    guard let size = UserSpace.read(r.x2, 8, { data -> UInt64 in
                        var value: UInt64 = 0
                        for i in 0..<8 { value |= UInt64(data[i]) << (8 * i) }
                        return value
                    }) else { return .error(14) }
                    Table.access { table in
                        if table.serialSize != size { table.resizedGroup = line.foreground }
                        table.serialSize = size
                    }
                    return .value(0)
                default: return line.ioctl(r.x1, r.x2)
                }
            case 6:
                #if NATIVE_DISK && hasFeature(Embedded)
                let failed = file.node.mount == 1 && !NativeFiles.writebackOK
                #endif
                close(fd)
                #if NATIVE_DISK && hasFeature(Embedded)
                if failed { return .error(5) }
                #endif
                return .value(0)
            case 41: return duplicate(fd, 0, fixed: false, cloexec: false)
            case 90: return duplicate(fd, Int(Int32(truncatingIfNeeded: r.x1)), fixed: true, cloexec: false)
            case 92:
                let arg = Int(Int32(truncatingIfNeeded: r.x2))
                switch r.x1 {
                case 0, 10, 17, 18, 23:
                    return duplicate(fd, arg, fixed: r.x1 == 10 || r.x1 == 18,
                                     cloexec: r.x1 == 17 || r.x1 == 18, clofork: r.x1 == 23)
                case 1: return .value((handle.closeOnExec ? 1 : 0) | (handle.closeOnFork ? 4 : 0)) // F_GETFD
                case 2: // F_SETFD
                    guard arg & ~5 == 0 else { return .error(22) }
                    descriptors[fd]?.closeOnExec = arg & 1 != 0
                    descriptors[fd]?.closeOnFork = arg & 4 != 0
                    return .value(0)
                case 3: return .value(UInt64(file.flags)) // F_GETFL
                case 4: // F_SETFL
                    // Permit a F_GETFL round trip on O_SEARCH/O_EXEC.
                    // F_SETFL never changes the access mode. Exclusive
                    // dispatch has already drained any buffered writes.
                    let mutable = Self.syncFlags | 12 // O_NONBLOCK and O_APPEND
                    guard arg & ~(0x40003 | Int(mutable)) == 0 else { return .error(22) }
                    Table.access { $0.files[handle.slot]?.flags = (file.flags & ~mutable) | (UInt32(arg) & mutable) }
                    return .value(0)
                case 19, 20:
                    guard case .shm(let i) = file.node else { return .error(22) }
                    return PosixSHM.access { $0.seal(i, r, writable: file.flags & 3 == 2) }
                case 21: return .value(0) // F_ISUNIONSTACK
                default: return nil
                }
            default:
                guard file.flags & 3 != 1 else { return .error(9) }
                if r.x8 == 3 {
                    #if GRAPHICS && FRAMEBUFFER
                    #if arch(arm64) && XFCE && !GOP
                    if file.node == .devctl {
                        guard uid == 0 else { return .error(13) }
                        return DisplayEvents.read(r.x1, r.x2)
                    }
                    #endif
                    if file.node == .drm { return .error(35) }
                    if file.node == .framebuffer { return .value(0) }
                    if file.node == .video || file.node == .mouse {
                        guard uid == 0 else { return .error(13) }
                        return Framebuffer.read(r.x1, r.x2, mouse: file.node == .mouse)
                    }
                    #endif
                    if case .pty(let i, let master) = file.node {
                        return Pseudoterminal.withPair(i) { $0.read(master: master, address: r.x1, length: r.x2) }
                    }
                    if case .channel(let i, _, _) = file.node { return Self.channelIO(i, r) }
                    if file.node == .null || file.node == .zero || file.node == .random {
                        return Self.readDevice(file.node, r.x1, r.x2)
                    }
                    if file.node == .console {
                        return line.read(r.x1, r.x2, nonblocking: mayYield || file.flags & 4 != 0)
                    }
                }
                let result = r.x8 == 3 ? Self.read(file, into: r.x1, count: r.x2) : list(file, r)
                if case .value(let bytes) = result { Table.access { $0.files[handle.slot]?.offset += Int(bytes) } }
                return result
            }
        default: return nil
        }
    }

    // uipc_usrreq.c uses a 16-byte sun_noname for unnamed local
    // endpoints. Name queries report the full size even on truncation.
    private static func pairNameSize(_ length: UInt64) -> UInt64? {
        UserSpace.read(length, 4) { bytes in
            var n: UInt64 = 0
            for i in 0..<4 { n |= UInt64(bytes[i]) << (8 * i) }
            return n
        }
    }

    private static func pairName(_ address: UInt64, _ size: UInt64, _ length: UInt64, full: Bool = false) -> Bool {
        let n = min(size, 16)
        if n != 0 && !UserSpace.write(address, n, { bytes in
            bytes.update(repeating: 0)
            bytes[0] = 16
            if n > 1 { bytes[1] = 1 }
        }) { return false }
        return UserSpace.write(length, 4) { $0.put(0, full ? 16 : n, width: 4) }
    }

    // LP64 msghdr. Only connected, unaddressed data messages are
    // supported here. Never silently drop requested ancillary transfers.
    private static func packetMessage(_ index: Int, _ r: UserFrame, datagram: Bool, waitAll: Bool) -> ResultCode {
        guard let message = UserSpace.read(r.x1, 48, { bytes in
            (fileWord(bytes, 0), fileWord(bytes, 16), fileWord(bytes, 24) & 0xffff_ffff,
             fileWord(bytes, 40) & 0xffff_ffff, fileWord(bytes, 8) & 0xffff_ffff)
        }) else { return .error(14) }
        guard message.2 <= 1024 else { return .error(40) }
        let flags = r.x2 & 0xffff_ffff
        if r.x8 == 28 {
            guard message.0 == 0, message.3 == 0, flags & ~0x20088 == 0 else { return .error(45) }
            return Pipes.writev(index, message.1, message.2, eor: flags & 8 != 0)
        }
        guard flags & ~(datagram ? 0x92 : 0xd2) == 0 else { return .error(45) }
        var vectors = r
        vectors.x1 = message.1
        vectors.x2 = message.2
        return readPacket(index, vectors, flags: flags, datagram: datagram,
                          header: r.x1, name: message.0, size: message.4, waitAll: waitAll)
    }

    private static func readPacket(_ index: Int, _ r: UserFrame, flags: UInt64, datagram: Bool,
                                   header: UInt64 = 0, name: UInt64 = 0, size: UInt64 = 0,
                                   waitAll: Bool = false) -> ResultCode {
        let end = Pipes.recordEnd(index)
        let peek = flags & 2 != 0
        // A datagram spans all iovecs. Peek into one record while
        // scattering, then consume it once, including any unread tail.
        let staged = datagram && end != nil
        var fault = false
        let result = Self.vectors(r, start: 0, waitRecord: waitAll ? index : nil) { address, length, offset in
            if end == offset { return .value(0) }
            let part = Pipes.read(index, address, length, peek: peek || staged, skip: peek || staged ? offset : 0)
            if case .error(14) = part { fault = true }
            return part
        }
        if staged && !peek {
            if case .value = result { Pipes.discardDatagram(index) }
            else if fault { Pipes.discardDatagram(index) }
        }
        if staged && fault { return .error(14) }
        guard case .value(let n) = result else { return result }
        var output = flags
        var reported = n
        if datagram {
            output &= ~16
            if let end, end > Int(n) {
                output |= 16
                if flags & 16 != 0 { reported = UInt64(end) }
            }
        } else if end == Int(n) { output |= 8 }
        if header != 0 {
            guard pairName(name, staged && name != 0 ? size : 0, header + 8),
                  UserSpace.write(header + 40, 8, { bytes in
                      bytes.put(0, 0, width: 4)
                      bytes.put(4, output, width: 4)
                  }) else { return .error(14) }
        }
        return .value(reported)
    }

    // copyinuio validates the complete list before the first transfer.
    // Snapshot descriptors so a readv destination may alias its own list.
    @inline(never)
    private static func vectors(_ r: UserFrame, start: Int, waitRecord: Int? = nil,
                                _ transfer: (UInt64, UInt64, Int) -> ResultCode) -> ResultCode {
        struct Vector {
            var address: UInt64 = 0
            var length: UInt64 = 0
        }
        var list = InlineArray<1024, Vector>(repeating: Vector())
        let count = Int(UInt32(truncatingIfNeeded: r.x2))
        guard count <= list.count else { return .error(22) }
        if count == 0 { return .value(0) }
        var requested: UInt64 = 0
        guard let valid = UserSpace.read(r.x1, UInt64(count * 16), { bytes in
            var remaining = UInt64(Int.max)
            for i in 0..<count {
                let length = Self.fileWord(bytes, i * 16 + 8)
                guard length <= remaining else { return false }
                remaining -= length
                list[i] = Vector(address: Self.fileWord(bytes, i * 16), length: length)
            }
            requested = UInt64(Int.max) - remaining
            return true
        }) else { return .error(14) }
        guard valid else { return .error(22) }
        if let waitRecord, Pipes.waitForRecord(waitRecord, bytes: requested) { return .error(35) }
        var total: UInt64 = 0
        for i in 0..<count where list[i].length != 0 {
            guard total <= UInt64(Int.max - start) else { return .error(22) }
            switch transfer(list[i].address, list[i].length, start + Int(total)) {
            case .error(let e): return total == 0 ? .error(e) : .value(total)
            case .value(let n):
                total += n
                if n != list[i].length { return .value(total) }
            }
        }
        return .value(total)
    }
}

#if NETWORK
extension Filesystem {
    func suppressesSignal(_ descriptor: UInt64, held: Int? = nil) -> Bool {
        switch ioNode(descriptor, held: held) {
        case .inet(let index, _, _): return Network.suppressesSignal(index)
        #if LOCAL_SOCKETS
        case .local(let index, _, _): return Table.access { $0.local.suppressesSignal(index) }
        #endif
        default: return false
        }
    }
}
#endif

#if NETWORK && LOCAL_SOCKETS
extension Filesystem {
    // bindat/connectat prepend a signed directory descriptor. Preserve the
    // caller's sockaddr for getsockname even after a rename of the directory.
    private func localPath(_ r: UserFrame, uid: UInt64, pid: UInt64, sending: NetworkIO? = nil) -> ResultCode? {
        let at = r.x8 == 538 || r.x8 == 539
        let binding = r.x8 == 104 || r.x8 == 538
        let dir = at ? Int(Int32(truncatingIfNeeded: r.x0)) : -100
        let socket = node(Int(Int32(truncatingIfNeeded: at ? r.x1 : r.x0)))
        if !at {
            // Other protocols handle ordinary bind and connect themselves.
            guard case .local = socket else { return nil }
        }
        if !binding && sending == nil, case .local(let index, _, _) = socket {
            // A fresh connect first detaches any old datagram peer,
            // even if resolving the new address subsequently fails.
            Table.access { $0.local.disconnectDatagram(index) }
        }
        let length = (sending?.nameLength ?? (at ? r.x3 : r.x2)) & 0xffff_ffff
        var address = LocalAddress()
        if let error = address.load(sending?.name ?? (at ? r.x2 : r.x1), length: length) { return .error(error) }
        guard let socket else { return .error(9) }
        guard case .local(let index, _, _) = socket else {
            return .error(socket.mode & 0o170000 == 0o140000 ? 45 : 38)
        }
        if binding {
            guard Table.access({ $0.local.canBind(index) }) else { return .error(22) }
        } else if let error = Table.access({ $0.local.connectError(index) }) {
            return .error(error)
        }
        let resolved = address.path {
            resolve($0, at: dir, allowEmpty: !binding && dir != -100, uid: uid, follow: !binding)
        }
        switch resolved {
        case .error(let error): return .error(error)
        case .found(let node):
            if binding { return .error(48) } // EADDRINUSE
            guard case .temporary(let inode) = node, Table.withVolume({ $0[inode].socket }) else {
                return .error(38)
            }
            if let error = node.access(2, uid: uid, groups: groups) { return .error(error) }
            if let sending {
                return Table.access { $0.local.datagramIO(index, io: sending, receiving: false, to: inode) }
            }
            let who = LocalPeer(uid: uid, pid: pid, groups: groups)
            return Table.access { $0.local.connect(index, inode: inode, credentials: who) }
        case .missing(let directory, let name, let whiteout):
            guard binding else { return .error(2) }
            // The persistent disk format stores regular files and directories only.
            guard let parent = directory.temporaryParent else { return .error(30) }
            guard !Table.onDisk(parent) else { return .error(45) }
            let mode = Table.access { $0.local.bindMode(index) }
            switch create(in: directory, name: name, mode: mode, uid: uid, directory: false, replacing: whiteout) {
            case .found(.temporary(let inode)):
                Table.access { table in
                    table.volume[inode].socket = true
                    table.volume[inode].opens += 1
                    table.local.bind(index, inode: inode, address: address)
                }
                return .value(0)
            case .error(let error): return .error(error)
            default: return .error(5)
            }
        }
    }

    // A pending socket already owns its endpoint. Reserve both descriptor
    // resources before dequeueing, including on a retry after EAGAIN.
    private mutating func localDescriptor(flags: UInt64, uid: UInt64,
                                          open: (inout LocalStreams) -> ResultCode) -> ResultCode {
        var target: Int?
        for fd in 0..<descriptorLimit where descriptors[fd] == nil { target = fd; break }
        guard let target else { return .error(24) }
        guard let slot = Table.available() else { return .error(23) }
        let result = Table.access { open(&$0.local) }
        guard case .value(let index) = result else { return result }
        let owner = UInt32(truncatingIfNeeded: uid)
        let group = UInt32(truncatingIfNeeded: groups.effective)
        install(.local(Int(index), uid: owner, gid: group),
                flags: Self.socketFlags(flags), at: target, slot: slot)
        return .value(UInt64(target))
    }

    private mutating func localIO(_ index: Int, _ r: UserFrame, uid: UInt64, pid: UInt64,
                                  realUID: UInt64?, realGID: UInt64?) -> ResultCode {
        let receiving = r.x8 == 3 || r.x8 == 27 || r.x8 == 29 || r.x8 == 120
        var io = NetworkIO()
        if let error = io.load(r, receiving: receiving, local: true) { return .error(error) }
        if Table.access({ $0.local.datagram(index) }) {
            if !receiving && io.name != 0 {
                return localPath(r, uid: uid, pid: pid, sending: io) ?? .error(38)
            }
            return Table.access { $0.local.datagramIO(index, io: io, receiving: receiving) }
        }
        var operation = LocalTransfer()
        if r.x8 == 28 && io.controlLength != 0 {
            let sender = LocalPeer(uid: uid, pid: pid, groups: groups,
                                   realUID: realUID ?? uid, realGID: realGID ?? groups.effective)
            if let error = operation.message.load(io, sender: sender, resolve: { fd in
                var grant = capability(UInt64(fd)) ?? Capability()
                // A descriptor received via SCM_RIGHTS keeps its grant,
                // independent of later dup, close, or sender slot reuse.
                if fd < descriptors.count, let handle = descriptors[fd],
                   let file = Table.file(handle.slot), file.node == .console, file.flags & 3 == 1 {
                    grant.limitConsoleOutput()
                    return (.value(UInt64(handle.slot)), grant)
                }
                return (transferable(fd, over: index), grant)
            }) {
                return .error(error)
            }
        } else if r.x8 == 27 && io.controlLength != 0 && io.flags & 2 == 0 {
            for i in 0..<descriptorLimit where descriptors[i] == nil {
                if !operation.targets.append(i) || operation.targets.full { break }
            }
        }
        let waitAll = receiving && io.flags & 0x40 != 0 && shouldBlock(r)
        let result = Table.access {
            $0.local.transfer(index, io: io, receiving: receiving, operation: &operation, waitAll: waitAll)
        }
        let rights = operation.message.rights
        for i in 0..<rights.count {
            switch operation.effect {
            case .none: break
            case .retain: Table.retainRight(rights[i], rights.grant(i))
            case .discard: Table.discardRight(rights[i], rights.grant(i))
            case .deliver:
                // Move the queue's reference only after all copyouts succeed.
                let grant = rights.grant(i)
                if grant.restricted { hasLimits = true }
                descriptors[operation.targets[i]] = Descriptor(slot: rights[i], capability: grant,
                    closeOnExec: io.flags & 0x40000 != 0, closeOnFork: io.flags & 0x400000 != 0)
            }
        }
        return result
    }

    mutating func localCall(_ r: UserFrame, uid: UInt64, pid: UInt64, realUID: UInt64? = nil, realGID: UInt64? = nil) -> ResultCode? {
        switch r.x8 {
        case 135: return socketpair(r, uid: uid, pid: pid)
        case 98, 104, 538, 539: return localPath(r, uid: uid, pid: pid)
        case 97:
            let type = r.x1 & 0xffff_ffff
            let kind = type & ~0x7000_0000
            guard r.x0 & 0xffff_ffff == 1, kind == 1 || kind == 2 || kind == 5 else { return nil }
            return localDescriptor(flags: type, uid: uid) { streams in
                guard let index = streams.open(datagram: kind == 2, seqpacket: kind == 5) else { return .error(55) }
                return .value(UInt64(index))
            }
        case 3, 4, 27...32, 54, 105, 106, 118, 120, 121, 133, 134, 541: break
        default: return nil
        }
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        guard fd >= 0, fd < descriptors.count, let handle = descriptors[fd],
              let file = Table.file(handle.slot), case .local(let index, _, _) = file.node else { return nil }
        switch r.x8 {
        case 106:
            let who = LocalPeer(uid: uid, pid: pid, groups: groups)
            return Table.access { $0.local.listen(index, backlog: Int32(truncatingIfNeeded: r.x1), credentials: who) }
        case 30, 541:
            let flags = r.x8 == 541 ? r.x3 & 0xffff_ffff : (file.flags & 4 != 0 ? 0x2000_0000 : 0)
            guard flags & ~0x7000_0000 == 0 else { return .error(22) }
            let accepted = localDescriptor(flags: flags, uid: uid) {
                $0.accept(index, address: r.x1, length: r.x2)
            }
            if case .value(let target) = accepted { inheritCapability(handle.capability, at: Int(target)) }
            return accepted
        case 54 where r.x1 != 0x4004_667f: return nil
        case 3, 4, 27, 28, 29, 120, 121, 133:
            return localIO(index, r, uid: uid, pid: pid, realUID: realUID, realGID: realGID)
        case 134:
            let result = Table.access { $0.local.call(index, r) }
            if case .value = result, UInt32(truncatingIfNeeded: r.x1) != 1 { Table.discardControls(index) }
            return result
        default: return Table.access { $0.local.call(index, r) }
        }
    }
}
#endif

#if hasFeature(Embedded)
extension Filesystem {
    // Like kern_sendfile.c, copy out the byte count after fo_sendfile,
    // including partial transmission on EAGAIN or EINTR. A bad count
    // pointer cannot undo bytes already handed to the socket.
    private static func reportSent(_ address: UInt64, _ count: UInt64) {
        if address != 0 { _ = UserSpace.write(address, 8) { $0.put(0, count) } }
    }

    static func releaseSendFile(_ job: SendFile, report address: UInt64 = 0) {
        reportSent(address, job.sent)
        if job.ownsWriter { job.endpoint.release() }
        if let i = job.vectors { Table.access { $0.sendVectors[i].active = false } }
        Table.release(job.input)
        Table.release(job.output)
    }

    private func beginSendFile(_ r: UserFrame, job: inout SendFile?) -> UInt64? {
        guard r.x2 <= Int.max else { return 22 }
        let fd = Int(Int32(truncatingIfNeeded: r.x0))
        guard fd >= 0, fd < descriptors.count, let input = descriptors[fd],
              let file = Table.file(input.slot), file.readable else { return 9 }
        func reject(_ error: UInt64) -> UInt64 {
            Self.reportSent(r.x5, 0)
            return error
        }
        guard !file.stream, file.node.mode & 0o170000 == 0o100000 else { return reject(22) }
        let out = Int(Int32(truncatingIfNeeded: r.x1))
        guard out >= 0, out < descriptors.count, let output = descriptors[out],
              let socket = Table.file(output.slot) else { return reject(9) }
        let endpoint: SendFile.Target
        switch socket.node {
        case .channel(let i, _, _):
            guard let info = Pipes.socketInfo(i) else { return reject(38) }
            if info.seqpacket || info.datagram { return reject(22) }
            endpoint = .pipe(i)
        #if NETWORK && LOCAL_SOCKETS
        case .local(let i, _, _):
            guard let e = Table.access({ $0.local.endpoint(i) }) else { return reject(57) }
            if Pipes.socketInfo(e)?.seqpacket == true { return reject(22) }
            endpoint = .pipe(e)
        #endif
        #if NETWORK
        case .inet(let i, _, _):
            if let error = Network.sendFileError(i) { return reject(error) }
            endpoint = .tcp(i)
        #if INTERFACES
        case .control: return reject(22)
        #endif
        #endif
        default: return reject(38)
        }
        let length = file.node.size
        let available = length > r.x2 ? length - r.x2 : 0
        let size = Int(min(available, r.x3 == 0 ? available : r.x3))
        var vectors: Int?
        if r.x4 != 0 {
            let error = Table.access { table -> UInt64? in
                for i in 0..<table.sendVectors.count where !table.sendVectors[i].active {
                    vectors = i
                    return table.sendVectors[i].load(r.x4, payload: size)
                }
                return 55 // ENOBUFS
            }
            if let error { return error }
        }
        Table.retain(input.slot)
        Table.retain(output.slot)
        job = SendFile(input: input.slot, output: output.slot, endpoint: endpoint,
                       vectors: vectors, position: Int(r.x2), remaining: size)
        return nil
    }

    // A file can be truncated by another process while we wait. Check the
    // current extent every time and never extend the original request.
    private static func advance(_ job: inout SendFile, file: Node) -> UInt64? {
        if !job.ownsWriter {
            guard job.endpoint.claim() else { return 35 }
            job.ownsWriter = true
        }
        if job.remaining > 0, case .pipe(let i) = job.endpoint,
           let error = Pipes.sendFileWait(i, need: job.remaining) {
            return error
        }
        if let i = job.vectors, let e = Table.access({
            $0.sendVectors[i].send(to: job.endpoint, trailers: false, sent: &job.sent)
        }) { return e }
        while job.remaining > 0 {
            let result: ResultCode
            if case .shm(let i) = file {
                result = PosixSHM.access {
                    $0.sendFile(i, at: job.position, count: job.remaining, endpoint: job.endpoint)
                }
            } else {
                result = file.window(at: job.position, count: job.remaining) {
                    job.endpoint.send($0)
                }
            }
            switch result {
            case .error(let e): return e
            case .value(0): job.remaining = 0
            case .value(let n):
                job.sent += n
                job.position += Int(n)
                job.remaining -= Int(n)
            }
        }
        if let i = job.vectors {
            return Table.access { $0.sendVectors[i].send(to: job.endpoint, trailers: true, sent: &job.sent) }
        }
        return nil
    }

    // nil suspends the syscall. A wakeup resumes the same cursor and
    // descriptions even if another thread reused the caller's fd numbers.
    func sendFile(_ r: UserFrame, pending: inout SendFile?) -> ResultCode? {
        if pending == nil, let e = beginSendFile(r, job: &pending) { return .error(e) }
        guard var job = pending, let file = Table.file(job.input),
              let socket = Table.file(job.output) else { return .error(9) }
        let error = Self.advance(&job, file: file.node)
        if error == 35 && socket.flags & 4 == 0 {
            pending = job
            return nil
        }
        pending = nil
        defer { Self.releaseSendFile(job, report: r.x5) }
        if let error { return .error(error) }
        if job.sent != 0 {
            file.node.accessed()
            if let i = file.node.watchIndex { Table.access { $0.report(i, Inotify.access) } }
        }
        return .value(0)
    }
}
#endif

// Dynamically mounted trees allocate from the same bounded volatile
// inode pool as /tmp. The covered directory and its children stay intact.
extension Filesystem {
    private struct Mounted {
        let covered: Directory
        let index: Int
        let id: UInt64
        let request: MountRequest
    }

    #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
    static func describeFAT(_ id: UInt64, _ body: (Span<UInt8>, Span<UInt8>, USBFAT, Bool) -> Void) -> Bool {
        Table.access { table in
            for k in 0..<table.mounts.count where table.mounts.span[k]?.id == id {
                guard let fat = table.fat[k] else { return false }
                let r = table.mounts[k]!.request
                body(r.path.span.extracting(0..<r.count), r.source.span.extracting(0..<r.sourceLength), fat, r.readOnly)
                return true
            }
            return false
        }
    }
    #endif
    static var liveMounts: UInt64 { Table.access { $0.live } }

    static func mountNumber(_ ordinal: UInt64) -> UInt64 {
        Table.access { table in
            var n: UInt64 = 0
            for i in 0..<table.mounts.count {
                guard let id = table.mounts.span[i]?.id else { continue }
                if n == ordinal { return id }
                n += 1
            }
            return 0
        }
    }

    static func describeMount(_ id: UInt64, _ body: (Span<UInt8>, Bool, Bool) -> Void) -> Bool {
        Table.access { table in
            for i in 0..<table.mounts.count where table.mounts.span[i]?.id == id {
                let request = table.mounts[i]!.request
                body(request.path.span.extracting(0..<request.count), request.fdesc, request.readOnly)
                return true
            }
            return false
        }
    }

    private static func mounted(_ node: Node) -> Node {
        guard let dir = node.directory else { return node }
        return Table.access { table in
            if table.live != 0 {
                for i in 0..<table.mounts.count where table.mounts.span[i]?.covered == dir {
                    return .dir(.scratch(table.mounts[i]!.index))
                }
            }
            return node
        }
    }

    private static func protectsMount(_ index: Int) -> Bool {
        Table.access { table in
            guard table.live != 0 else { return false }
            if table.volume[index].mountedRoot { return true }
            for i in 0..<table.mounts.count {
                guard case .scratch(let point) = table.mounts.span[i]?.covered else { continue }
                var ancestor = point
                while ancestor >= 0 {
                    if ancestor == index { return true }
                    ancestor = table.volume[ancestor].parent
                }
            }
            return false
        }
    }

    // Only mount onto a canonical absolute path. This also keeps statfs
    // names valid after unsuccessful attempts to move a mounted ancestor.
    private static func canonical(_ path: Span<UInt8>, _ point: Directory) -> Bool {
        var dir = point
        var end = path.count
        while case .scratch(let i) = dir {
            let name = Table.withVolume { $0[i].name }
            guard name.count > 0, name.count < end else { return false }
            end -= name.count
            for j in 0..<name.count where path[end + j] != name.bytes[j] { return false }
            end -= 1
            guard path[end] == 47 else { return false }
            dir = dir.parent
        }
        return dir.fixedPath { prefix in
            guard prefix.count == end else { return false }
            for j in 0..<end where path[j] != prefix[j] { return false }
            return true
        } == true
    }

    // FreeBSD /sbin/umount prefers this form. Match both fsid words so
    // that an old or mistyped identifier never unmounts another tree.
    private static func fsidRoot(_ name: Span<UInt8>) -> Lookup {
        guard name.count >= 8, name.extracting(0..<5).equals("FSID:") else { return .error(22) }
        var split = 5
        while split < name.count && name[split] != 58 { split += 1 }
        guard split < name.count,
              let id = MountRequest.number(name.extracting(5..<split), base: 10),
              let type = MountRequest.number(name.extracting((split + 1)..<name.count), base: 10) else {
            return .error(22)
        }
        return Table.access { table in
            for k in 0..<table.mounts.count {
                guard let tree = table.mounts.span[k], tree.id == id,
                      type == tree.request.typeNumber else { continue }
                return .found(.dir(.scratch(tree.index)))
            }
            return .error(2)
        }
    }

    private func detach(_ path: UInt64, flags: UInt64) -> ResultCode {
        guard flags & 0xffff_ffff & ~0x0c08_0000 == 0 else { return .error(45) }
        let lookupResult: Lookup
        if flags & 0x0800_0000 != 0 {
            lookupResult = UserSpace.string(path, limit: 1024, tooLong: Lookup.error(63)) {
                Self.fsidRoot($0)
            } ?? .error(14)
        } else {
            lookupResult = lookup(path, uid: 0)
        }
        switch lookupResult {
        // kern_unmount compares the mount list even if namei failed.
        // A missing path and a non-mount both give EINVAL. A stale
        // MNT_BYFSID request still reports ENOENT.
        case .error(2) where flags & 0x0800_0000 == 0: return .error(22)
        case .error(let e): return .error(e)
        case .missing: return .error(22)
        case .found(let node):
            guard case .dir(.scratch(let root)) = node else { return .error(22) }
            guard flags & 0x80000 == 0 else { return .error(45) } // MNT_FORCE
            return Table.access { table in
                for k in 0..<table.mounts.count where table.mounts.span[k]?.index == root {
                    let id = table.mounts[k]!.id
                    // Check the entire mount, including unlinked files and
                    // references held by other processes, before discarding.
                    var entries = table.inodes()
                    while let i = entries.next() {
                        guard table.volume[i].device == id else { continue }
                        if table.volume[i].opens != 0 || table.notify.pins(i) { return .error(16) }
                        #if PACKAGES
                        if table.volume[i].pinned(i) { return .error(16) }
                        #endif
                    }
                    entries = table.inodes()
                    while let i = entries.next() {
                        guard table.volume[i].device == id else { continue }
                        table.attributes.clear(i)
                        table.discardTemporary(i)
                        table.volume[i] = TemporaryFile()
                    }
                    #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                    table.fat[k] = nil
                    #endif
                    table.mounts[k] = nil
                    table.live -= 1
                    return .value(0)
                }
                return .error(22)
            }
        }
    }

    func mountCall(_ r: UserFrame, uid: UInt64) -> ResultCode {
        guard uid == 0, root == .root, firstRoot == nil else { return .error(1) }
        if r.x8 == 22 { return detach(r.x0, flags: r.x1) }
        var request = MountRequest()
        if let e = request.load(r) { return .error(e) }
        #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
        var medium: USBMedia?
        if request.msdos {
            let source = request.source.span.extracting(5..<request.sourceLength)
            _ = USBHost.visit { name, disk in
                guard name.count == source.count else { return true }
                for j in 0..<name.count where name[j] != source[j] { return true }
                medium = disk
                return false
            }
            guard let disk = medium else { return .error(6) }
            if Table.access({ $0.busy(disk) }) { return .error(16) }
        }
        #endif
        let path = request.path.span.extracting(0..<request.count)
        let node: Node
        switch resolve(path, uid: uid) {
        case .missing: return .error(2)
        case .error(let e): return .error(e)
        case .found(let found): node = found
        }
        guard let target = node.directory else { return .error(20) }
        let parent: Int
        let name: TemporaryFile.Name
        let original: FilePermissions
        let base: Bool
        switch target {
        case .scratch(let i):
            guard node.mount == 3 else { return .error(45) }
            let file = Table.withVolume { $0[i] }
            guard file.opens == 0 else { return .error(16) }
            (parent, name, original, base) = (file.parent, file.name, file.attributes, false)
        case .base(let index):
            // Permit mounts on empty immutable directories such as /mnt
            // and /var/cron/tabs. Don't shadow package overlays, other
            // mounts or any children of the distribution image.
            guard node.mount == 1, let info = BaseImage.stat(index) else { return .error(45) }
            var empty = true
            BaseImage.visit(index) { _, _ in empty = false; return false }
            #if NATIVE_DISK
            if empty { NativeFiles.visit(index) { _, _ in empty = false; return false } }
            #endif
            guard empty else { return .error(45) }
            var first = path.count
            while first > 0 {
                if path[first - 1] == 47 { break }
                first -= 1
            }
            guard first > 0, first < path.count, path.count - first <= 255 else { return .error(22) }
            parent = -1
            name = TemporaryFile.Name(path.extracting(first..<path.count))
            original = FilePermissions(uid: info.uid, gid: info.gid, mode: info.mode & 0o1777)
            base = true
        default: return .error(45)
        }
        guard Self.canonical(path, target) else { return .error(22) }
        return Table.access { table in
            guard table.live < table.mounts.count, table.nextMount <= Int32.max else { return .error(28) }
            var entries = table.inodes(creating: true)
            while let i = entries.next() {
                guard table.volume[i].reusable(i) else { continue }
                let id = table.nextMount
                var file = TemporaryFile()
                file.name = name
                file.parent = parent
                file.isDirectory = true
                file.device = id
                file.mountedRoot = true
                file.descriptorRoot = request.fdesc
                file.readOnly = request.readOnly || request.fdesc
                file.attributes = FilePermissions(uid: request.uid ?? original.uid,
                                                  gid: request.gid ?? original.gid,
                                                  mode: request.fdesc ? 0o555 : request.dirMask ?? request.mode ?? original.mode)
                if let now = FileTime.now { file.times = FileTimes(access: now, modified: now, changed: now, birth: now) }
                for k in 0..<table.mounts.count where table.mounts.span[k] == nil {
                    if base { file.baseMount = UInt8(k + 1) }
                    table.mounts[k] = Mounted(covered: target, index: i, id: id, request: request)
                    table.nextMount += 1
                    table.live += 1
                    table.attributes.clear(i)
                    table.discardTemporary(i)
                    table.volume[i] = file
                    #if NATIVE_DISK && !XFCE && !STORAGE && hasFeature(Embedded)
                    if let medium, !table.attachFAT(k, disk: medium) {
                        for j in 0..<table.volume.count where table.volume[j].device == id {
                            table.volume[j] = TemporaryFile()
                        }
                        table.mounts[k] = nil
                        table.live -= 1
                        return .error(22)
                    }
                    #endif
                    return .value(0)
                }
            }
            return .error(28)
        }
    }
}

// FreeBSD 15.2 LP64 kinfo_file. KERN_PROC_CWD returns one full record.
// KERN_PROC_FILEDESC trims path padding and aligns each record to 8 bytes.
// Do not build a per-process array of these 1392-byte records on the stack.
extension Filesystem {
    private struct ReportPath {
        var bytes = InlineArray<1024, UInt8>(repeating: 0)
        var count = 0

        mutating func set(_ dir: Span<UInt8>, leaf: Span<UInt8> = .init()) {
            let slash = dir.count > 1 && !leaf.isEmpty
            let start = dir.count + (slash ? 1 : 0)
            guard start + leaf.count < bytes.count else { return }
            for i in 0..<dir.count { bytes[i] = dir[i] }
            if slash { bytes[dir.count] = 47 }
            for i in 0..<leaf.count { bytes[start + i] = leaf[i] }
            count = start + leaf.count
        }
    }

    private func reportPath(_ node: Node) -> ReportPath {
        var path = ReportPath()
        switch node {
        case .dir(let dir):
            if visible(dir) { _ = directoryPath(dir) { path.set($0); return .value(0) } }
        case .temporary(let i):
            // Reconstruct the current path after rename. Unlinked files
            // retain their file ID, but their parent can have been reused.
            let (parent, name) = Table.withVolume { ($0[i].parent, $0[i].name) }
            let dir = Directory.temporary(parent)
            if name.count > 0 && visible(dir) {
                _ = directoryPath(dir) {
                    path.set($0, leaf: name.bytes.span.extracting(0..<name.count))
                    return .value(0)
                }
            }
        case .base(let index):
            if let parent = node.metadata?.parent, visible(.base(parent)) {
                _ = BaseImage.path(index) { visiblePath($0) { path.set($0) } }
            }
        case .world(let index, _) where root == .root:
            _ = World.withEntry(index) { name, _ in path.set(name) }
        default:
            if root == .root && node.device {
                let dir: Directory
                if case .pty(_, false) = node { dir = .pts } else { dir = .dev }
                dir.visit { name, child in
                    guard child == node else { return true }
                    _ = dir.fixedPath { path.set($0, leaf: name) }
                    return false
                }
            }
        }
        return path
    }

    private static func fileDetails(_ node: Node, _ file: File?, into out: inout MutableSpan<UInt8>) {
        var kind: UInt64 = 1 // KF_TYPE_VNODE
        switch node {
        case .process(let i):
            kind = 11
            out.put(304, UInt64(i + 1), width: 4)
        case .event(_, let semaphore):
            kind = 13
            out.put(32, file?.counter ?? 0)
            out.put(40, semaphore ? 1 : 0, width: 4)
        case .channel(let i, _, _):
            let socket = Pipes.socketInfo(i)
            kind = socket == nil ? 3 : 2
            if let info = socket {
                out.put(36, 1, width: 4) // AF_LOCAL
                out.put(40, info.datagram ? 2 : (info.seqpacket ? 5 : 1), width: 4)
                out.put(332, Pipes.count(i), width: 4)
            } else {
                out.put(320, Pipes.count(i), width: 4)
                out.put(332, Pipes.socketCapacity, width: 4)
            }
        case .kqueue: kind = 5
        case .mq: kind = 7
        case .shm: kind = 8
        case .ksem: kind = 9
        case .pty(let i, true):
            kind = 10
            let dev = Node.pty(i, master: false).inode
            out.put(304, dev, width: 4)
            out.put(312, dev)
        case .timer: kind = 14
        case .notify(let index, _, _):
            kind = 15
            let pending = Table.access { ($0.notify.queues[index].count, $0.notify.queues[index].bytes) }
            out.put(32, UInt64(pending.0))
            out.put(40, pending.1)
        case .jail(let ticket, _):
            kind = 16
            out.put(32, ticket & 0xfffff, width: 4)
        case .revoked: kind = 255
        default:
            if node.mount == 5 { kind = 2; break } // sockets
            let mode = node.mode
            let type: UInt64
            switch mode & 0o170000 {
            case 0o100000: type = 1
            case 0o040000: type = 2
            case 0o060000: type = 3
            case 0o020000: type = 4
            case 0o120000: type = 5
            case 0o140000: type = 6
            case 0o010000:
                type = 7 // KF_VTYPE_VFIFO
                if file?.fifo != nil { kind = 4 } // O_PATH is still KF_TYPE_VNODE
            default: type = 255
            }
            var links = node.metadata?.links ?? node.directory?.links ?? 1
            var rdev: UInt64 = node.device ? node.inode : 0
            if case .temporary(let i) = node {
                Table.withVolume {
                    links = UInt64($0[i].links)
                    if case .device(let number, _) = $0[i].special { rdev = number }
                }
            }
            out.put(32, type, width: 4)
            out.put(280, links)
            out.put(288, node.mount)
            out.put(296, rdev)
            out.put(304, node.inode)
            out.put(312, node.size)
            out.put(320, node.mount, width: 4)
            out.put(324, rdev, width: 4)
            out.put(328, mode, width: 2)
        }
        out.put(4, kind, width: 4)
        // An omitted protocol-specific payload is not a valid snapshot.
        switch kind {
        case 1, 3, 4, 10, 11, 13, 15, 16: out.put(336, 1, width: 2) // KF_ATTR_VALID
        default: break
        }
    }

    func sameRoot(as other: borrowing Filesystem) -> Bool { root == other.root }

    func processFiles(_ r: UserFrame, cwdOnly: Bool) -> ResultCode {
        let capacity: UInt64
        if r.x2 != 0 {
            guard let limit = UserSpace.read(r.x3, 8, { Self.fileWord($0, 0) }) else { return .error(14) }
            capacity = limit
        } else { capacity = .max }
        var used: UInt64 = 0
        var failure: UInt64?
        func emit(_ node: Node, fd: Int, file: File? = nil, rights: Capability? = nil) {
            guard failure == nil else { return }
            let path = reportPath(node)
            let size = cwdOnly ? 1392 : (368 + path.count + 8) & ~7
            guard UInt64(size) <= capacity - used else { failure = 12; return }
            if r.x2 != 0 {
                let (address, wrapped) = r.x2.addingReportingOverflow(used)
                guard !wrapped, UserSpace.write(address, UInt64(size), { out in
                    out.update(repeating: 0)
                    out.put(0, UInt64(size), width: 4)
                    out.put(8, UInt64(truncatingIfNeeded: fd), width: 4)
                    out.put(12, UInt64(truncatingIfNeeded: file?.references ?? -1), width: 4)
                    var flags: UInt64 = fd == -6 ? 3 : 1
                    if let file {
                        flags = file.readable ? 1 : 0
                        if file.flags & 3 != 0 { flags |= 2 }
                        if file.flags & 8 != 0 { flags |= 4 }
                        if file.flags & 4 != 0 { flags |= 0x20 }
                        if file.flags & 0x40000 != 0 { flags |= 0x4000 }
                        if file.lock != nil { flags |= 0x80 }
                    }
                    out.put(16, flags, width: 4)
                    out.put(24, UInt64(truncatingIfNeeded: file?.offset ?? -1))
                    Self.fileDetails(node, file, into: &out)
                    Capability.export(rights, into: &out, at: 344)
                    for i in 0..<path.count { out[368 + i] = path.bytes[i] }
                }) else { failure = 14; return }
            }
            used += UInt64(size)
        }
        if !cwdOnly {
            if let textSlot, let image = Table.access({ $0.images[textSlot] }) {
                switch image {
                case .temporary(let i): emit(.temporary(i), fd: -5)
                case .immutable(let inode):
                    if let node = imageNode(inode, uid: 0) { emit(node, fd: -5) }
                #if NATIVE_DISK
                case .detached: break
                #endif
                }
            }
            if controllingTTY != nil {
                if let pty { emit(.pty(pty.index, master: false), fd: -6) }
                else { emit(.console, fd: -6) }
            }
        }
        emit(.dir(cwd), fd: -1)
        if !cwdOnly {
            emit(.dir(root), fd: -2)
            for fd in 0..<descriptors.count {
                guard failure == nil else { break }
                guard let handle = descriptors[fd], let file = Table.file(handle.slot) else { continue }
                emit(file.node, fd: fd, file: file, rights: handle.capability)
            }
        }
        if failure == nil || failure == 12 {
            guard UserSpace.write(r.x3, 8, { $0.put(0, used) }) else { return .error(14) }
        }
        if let failure { return .error(failure) }
        return .value(0)
    }
}
