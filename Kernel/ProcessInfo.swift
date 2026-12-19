// The scheduler owns process identity and lifetime. Copy the command and
// resolved exec path without exposing kernel pointers or Swift layouts.
struct ProcessInfo {
    typealias Terminal = (device: UInt64, foreground: UInt64)
    typealias Rows = ProcessSlots<Record?>
    typealias Command = InlineArray<20, UInt8> // MAXCOMLEN + NUL
    typealias ThreadSlots<Element> = PeerSlots<Element>
    // FreeBSD LP64 rusage. Use the same value snapshot for getrusage,
    // wait and KERN_PROC, including short sysctl output buffers.
    struct Usage {
        var userUS: UInt64 = 0
        var systemUS: UInt64 = 0
        var maxRSS: UInt64 = 0
        var faults: UInt64 = 0
        var signals: UInt64 = 0
        var voluntary: UInt64 = 0
        var involuntary: UInt64 = 0

        var runtime: UInt64 { userUS &+ systemUS }

        func encode(_ put: (Int, UInt64) -> Void) {
            put(0, userUS / 1_000_000)
            put(8, userUS % 1_000_000)
            put(16, systemUS / 1_000_000)
            put(24, systemUS % 1_000_000)
            put(32, maxRSS)
            put(64, faults)
            put(120, signals)
            put(128, voluntary)
            put(136, involuntary)
        }
    }

    enum IOWaitReason {
        case read, write, console, select(console: Bool), kevent(console: Bool)

        var watchesConsole: Bool {
            switch self {
            case .console, .select(console: true), .kevent(console: true): true
            default: false
            }
        }
    }

    struct Thread {
        let pid: UInt64
        let tid: UInt64
        let name: Command?
        let priority: UInt8 // relative to the minimum for this class
        var priorityClass: UInt8 = 3
        let runnable: Bool
        var ioWait: IOWaitReason?
        var usage = Usage()
        var pctCPU: UInt64 = 0
        var sleepSeconds: UInt64 = 0
        var lastCPU: UInt8 = 0
    }
    enum State: Equatable {
        case running, runnable, sleeping, stopped
        case zombie(UInt16) // wait status, including signal bits
    }

    enum Protection {
        case normal, protected, inheritable

        mutating func apply(_ flags: UInt32) {
            if flags & 15 == 2 { self = .normal } // PPROT_CLEAR
            else if flags & 0x20 != 0 { self = .inheritable }
            else if self == .normal { self = .protected }
        }

        var child: Self { self == .inheritable ? .inheritable : .normal }
    }

    struct Record {
        var pid: UInt64, ppid: UInt64, uid: UInt64, jid: UInt64
        var group: UInt64, session: UInt64
        var tty: Terminal?
        var state: State
        var thread: Thread
        let threadCount: Int
        let traced: Bool
        fileprivate let command: Command
        fileprivate let nice: Int32
        fileprivate let loginName: InlineArray<18, UInt8>
        fileprivate let loginClass: InlineArray<18, UInt8>
        fileprivate let realUID, savedUID, realGID, savedGID: UInt64
        fileprivate let groups: InlineArray<16, UInt32>
        fileprivate let groupCount: Int
        fileprivate let groupOverflow: Bool
        var started: (seconds: UInt64, micros: UInt64) = (0, 0)
        var children = Usage()
        var residentSeconds: UInt64 = 0
        var hadThreads = false
        var footprint = MemoryUsage()
        var protection = Protection.normal

        func matches(_ selector: UInt64, _ argument: UInt64) -> Bool {
            switch selector {
            case 0, 8: return true              // ALL, PROC
            case 1: return pid == argument      // PID
            case 2: return group == argument    // PGRP
            case 3: return session == argument  // SESSION
            case 4: return tty?.device == argument // TTY
            case 5: return uid == argument      // UID
            case 6: return realUID == argument  // RUID
            case 10: return realGID == argument // RGID
            case 11: return groups[0] == argument // GID
            default: return false
            }
        }

        // FreeBSD 15.2 sys/user.h, struct kinfo_proc on LP64 arm64 and amd64.
        // Untracked accounting, signal detail and padding stay zero.
        static let size = 1088
        func encode(_ bytes: inout MutableSpan<UInt8>, at base: Int, running: Record?) {
            func put(_ index: Int, _ value: UInt64, _ width: Int = 4) {
                for i in 0..<width where base + index + i < bytes.count {
                    bytes[base + index + i] = UInt8(truncatingIfNeeded: value >> (i * 8))
                }
            }
            put(0, UInt64(Self.size))
            put(72, pid)
            put(76, ppid)
            put(80, group)
            // A child can change its session's foreground group after fork.
            if let tty {
                var foreground = tty.foreground
                if let live = running?.tty, running?.session == session, live.device == tty.device {
                    foreground = live.foreground
                }
                put(84, foreground)
                put(92, session) // ki_tsid
            }
            put(88, session)
            put(100, tty?.device ?? .max) // ki_tdev_freebsd11
            put(168, uid)
            put(172, realUID)
            put(176, savedUID)
            put(180, realGID)
            put(184, savedGID)
            put(188, UInt64(groupCount), 2)
            for i in 0..<groupCount { put(192 + 4 * i, UInt64(groups[i])) }
            // ki_size counts bytes. The resident set and segment sizes
            // are page counts. A zombie no longer owns an address space.
            switch state {
            case .zombie: break
            default:
                put(256, footprint.virtual, 8)
                put(264, footprint.resident / 4096, 8)
                put(280, footprint.text / 4096, 8)
                put(288, footprint.data / 4096, 8)
                put(296, footprint.stack / 4096, 8)
            }
            put(308, thread.pctCPU)
            put(316, thread.sleepSeconds)
            put(320, residentSeconds)
            put(328, thread.usage.runtime, 8)
            put(336, started.seconds, 8)
            put(344, started.micros, 8)
            put(352, children.runtime / 1_000_000, 8)
            put(360, children.runtime % 1_000_000, 8)
            // P_INMEM, P_CONTROLT, P_JAILED, P_TRACED, P_PROTECTED
            var flags: UInt64 = 0x10000000 | (tty == nil ? 0 : 2) | (jid == 0 ? 0 : 0x01000000) | (traced ? 0x800 : 0)
            if hadThreads || threadCount > 1 { flags |= 0x80 } // P_HADTHREADS
            if protection != .normal { flags |= 0x00100000 }
            put(368, flags)
            if protection == .inheritable { put(580, 1) } // ki_flag2, P2_INHERIT_PROTECTED
            put(376, (pid == session ? 2 : 0) | (tty == nil ? 0 : 1)) // KI_SLEADER, KI_CTTY
            switch state {
            case .running, .runnable: put(388, 2, 1) // SRUN
            case .sleeping: put(388, 3, 1) // SSLEEP
            case .stopped: put(388, 4, 1) // SSTOP
            case .zombie(let status):
                put(304, UInt64(status), 2) // ki_xstat
                put(388, 5, 1) // SZOMB
            }
            put(389, UInt64(truncatingIfNeeded: nice), 1)
            // ki_tdname holds 16 bytes plus NUL, the tail is in ki_moretdname.
            let name = thread.name ?? command
            for i in 0..<19 { put(i < 16 ? 394 + i : 502 + i - 16, UInt64(name[i]), 1) }
            // ki_wmesg follows ki_tdname in the FreeBSD LP64 record.
            if state == .sleeping, let reason = thread.ioWait {
                func message(_ label: String) {
                    let name = label.utf8Span.span
                    for i in 0..<name.count { put(411 + i, UInt64(name[i]), 1) }
                }
                switch reason {
                case .read: message("piperd")
                case .write: message("pipewr")
                case .select: message("select")
                case .kevent: message("kqread")
                case .console: message("ttyin")
                }
            }
            for i in 0..<loginName.count where base + 420 + i < bytes.count {
                bytes[base + 420 + i] = loginName[i]
            }
            for i in 0..<command.count where base + 447 + i < bytes.count {
                bytes[base + 447 + i] = command[i]
            }
            for i in 0..<loginClass.count where base + 484 + i < bytes.count {
                bytes[base + 484 + i] = loginClass[i]
            }
            put(560, tty?.device ?? .max, 8) // ki_tdev or NODEV
            let last = UInt64(thread.lastCPU)
            put(392, state == .running ? last : .max, 1)
            put(393, last, 1)
            put(568, state == .running ? last : .max)
            put(572, last)
            if groupOverflow { put(588, 0x8000_0000) } // KI_CRF_GRP_OVERFLOW
            put(592, running?.jid == jid ? 0 : jid)
            put(596, UInt64(threadCount))
            put(600, thread.tid)
            put(604, UInt64(thread.priorityClass), 1)
            let base: UInt64 = thread.priorityClass == 3 ? 56 : 8
            for i in 605...607 { put(i, base + UInt64(thread.priority), 1) }
            thread.usage.encode { put(608 + $0, $1, 8) }
            // FreeBSD fills only the two child timevals in ki_rusage_ch.
            children.encode { if $0 < 32 { put(752 + $0, $1, 8) } }
            put(1072, 1)       // PS_INMEM
        }
    }

    // Capture the resolved spelling, independent of argv[0] and ki_comm.
    // Keeping this out of Record avoids a 1 KiB copy per row in ps.
    struct Image {
        var bytes = InlineArray<1024, UInt8>(repeating: 0)
        var size = 0

        init() {}
        init(_ path: Span<UInt8>, leaf: Span<UInt8> = .init()) {
            let slash = path.count > 1 && leaf.count > 0
            let offset = path.count + (slash ? 1 : 0)
            guard !path.isEmpty, path[0] == 47, offset + leaf.count < bytes.count else { return }
            for i in 0..<path.count { bytes[i] = path[i] }
            if slash { bytes[path.count] = 47 }
            for i in 0..<leaf.count { bytes[offset + i] = leaf[i] }
            size = offset + leaf.count + 1
        }

        func copyOut(_ r: UserFrame) -> ResultCode {
            guard size > 0 else { return .error(2) }
            var count = UInt64(size)
            if r.x2 != 0 {
                guard let capacity = UserSpace.read(r.x3, 8, { $0.littleWord(at: 0) }) else { return .error(14) }
                count = min(count, capacity)
                if count > 0 && !UserSpace.write(r.x2, count, { output in
                    for i in 0..<output.count { output[i] = bytes[i] }
                }) { return .error(14) }
            }
            guard UserSpace.write(r.x3, 8, { $0.storeWord(count, at: 0) }) else { return .error(14) }
            return count == UInt64(size) ? .value(0) : .error(12)
        }
    }
    var image = Image()
    private(set) var name = Command(repeating: 0)

    #if ABI_GAPS
    // Per executable, record the first ENOSYS and EOPNOTSUPP for each
    // FreeBSD slot. Do not print arguments or dereference user addresses.
    private var gaps = InlineArray<20, UInt64>(repeating: 0)
    mutating func observe(_ number: UInt64, _ error: UInt64) {
        guard number < 640 && (error == 78 || error == 45) else { return }
        let index = Int(number / 64) + (error == 78 ? 0 : 10)
        let bit = UInt64(1) << (number % 64)
        guard gaps[index] & bit == 0 else { return }
        gaps[index] |= bit
        Console.write("[abi-gap ")
        Console.hex(number)
        Console.write(" ")
        Console.hex(error)
        Console.write(" ")
        for i in 0..<name.count {
            let ch = name[i]
            if ch == 0 { break }
            let printable = (48...57).contains(ch) || (65...90).contains(ch) ||
                (97...122).contains(ch) || ch == 45 || ch == 46 || ch == 95
            uart_write(printable ? ch : 95)
        }
        Console.write("]\n")
    }
    #endif

    #if GRAPHICS && STORAGE && MULTIUSER
    func named(_ command: String) -> Bool {
        let count = command.utf8Span.span.count
        return count < name.count && name[count] == 0 && name.span.extracting(0..<count).equals(command)
    }
    #endif

    mutating func rename(_ path: Span<UInt8>) {
        #if ABI_GAPS
        gaps = InlineArray<20, UInt64>(repeating: 0)
        #endif
        image = Image(path)
        var start = 0
        for i in 0..<path.count where path[i] == 47 { start = i + 1 }
        name = Command(repeating: 0)
        for i in 0..<min(name.count - 1, path.count - start) { name[i] = path[start + i] }
    }

    func record(pid: UInt64, ppid: UInt64, uid: UInt64, group: UInt64, session: UInt64,
                loginName: Span<UInt8> = .init(), tty: Terminal? = nil,
                state: State, nice: Int32 = 0, loginClass: Span<UInt8> = .init(),
                realUID: UInt64? = nil, savedUID: UInt64? = nil, gid: UInt64? = nil,
                realGID: UInt64? = nil, savedGID: UInt64? = nil, groups: Span<UInt32> = .init(),
                thread: Thread? = nil, threadCount: Int = 1, jid: UInt64 = 0, traced: Bool = false) -> Record {
        // ki_login has a smaller ABI buffer than the session's MAXLOGNAME.
        var sessionName = InlineArray<18, UInt8>(repeating: 0)
        for i in 0..<min(loginName.count, sessionName.count - 1) { sessionName[i] = loginName[i] }
        var login = InlineArray<18, UInt8>(repeating: 0)
        for i in 0..<min(loginClass.count, login.count - 1) {
            if loginClass[i] == 0 { break }
            login[i] = loginClass[i]
        }
        // kinfo_proc retains the legacy effective-GID-first representation.
        let effective = gid ?? uid
        var ids = InlineArray<16, UInt32>(repeating: 0)
        ids[0] = UInt32(truncatingIfNeeded: effective)
        let copied = min(groups.count, ids.count - 1)
        for i in 0..<copied { ids[i + 1] = groups[i] }
        let active = thread ?? Thread(pid: pid, tid: 100000 + pid, name: nil, priority: 83, runnable: true)
        return Record(pid: pid, ppid: ppid, uid: uid, jid: jid, group: group, session: session,
                      tty: tty, state: state, thread: active, threadCount: threadCount, traced: traced,
                      command: name, nice: nice, loginName: sessionName, loginClass: login,
                      realUID: realUID ?? uid, savedUID: savedUID ?? uid,
                      realGID: realGID ?? effective, savedGID: savedGID ?? effective,
                      groups: ids, groupCount: 1 + copied, groupOverflow: copied < groups.count)
    }

    // These KERN_PROC nodes take exactly one more MIB component. They
    // return LP64 scalars, a string or an array, never kinfo_proc records.
    enum Detail: UInt64 {
        case vector = 9, groups = 34, psStrings = 38, umask = 39, nfds = 43

        static func reply(_ r: UserFrame, size: UInt64,
                          _ fill: (inout MutableSpan<UInt8>) -> Void) -> ResultCode {
            var count = size
            if r.x2 != 0 {
                if r.x3 != 0 {
                    guard let capacity = UserSpace.read(r.x3, 8, { $0.littleWord(at: 0) }) else { return .error(14) }
                    count = min(count, capacity)
                } else { count = 0 }
                if count != 0 && !UserSpace.write(r.x2, count, fill) { return .error(14) }
            }
            if r.x3 != 0 && !UserSpace.write(r.x3, 8, { $0.storeWord(count, at: 0) }) { return .error(14) }
            return count == size ? .value(0) : .error(12)
        }

        static func number(_ r: UserFrame, _ value: UInt64, size: UInt64) -> ResultCode {
            reply(r, size: size) { out in
                for i in 0..<out.count { out[i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
            }
        }
    }

    static func call(_ r: UserFrame, namedTable: UInt64? = nil, pathname: (UInt64) -> Image? = { _ in nil },
                     files: (UInt64, Bool) -> ResultCode = { _, _ in .error(2) },
                     detail: (Detail, UInt64) -> ResultCode = { _, _ in .error(2) },
                     populate: (inout Rows, inout ThreadSlots<Thread?>, Bool) -> Void) -> ResultCode? {
        let n: UInt64
        let mib: (UInt64, UInt64, UInt64)
        if r.x8 == 570 {
            guard let namedTable else { return nil }
            n = 3
            mib = (14 << 32 | 1, namedTable, 0)
        } else {
            guard r.x8 == 202 else { return nil }
            n = r.x1 & 0xffff_ffff
            guard n >= 3 && n <= 24 else { return nil }
            guard let input = UserSpace.read(r.x0, n * 4, { bytes in
                (bytes.littleWord(at: 0), bytes.littleWord(at: 4) >> 32,
                 n == 4 ? bytes.littleWord(at: 8) >> 32 : 0)
            }) else { return .error(14) }
            guard input.0 == (14 << 32 | 1) else { return nil } // CTL_KERN, KERN_PROC
            mib = input
        }
        if let kind = Detail(rawValue: mib.1) {
            guard r.x4 == 0 else { return .error(1) }
            guard n == 4 else { return .error(22) }
            return detail(kind, mib.2)
        }
        guard n <= 4 else { return nil }
        if mib.1 == 33 || mib.1 == 42 { // KERN_PROC_FILEDESC, KERN_PROC_CWD
            guard n == 4 else { return .error(22) }
            guard r.x4 == 0 else { return .error(1) }
            return files(mib.2, mib.1 == 42)
        }
        if mib.1 == 12 { // KERN_PROC_PATHNAME
            guard n == 4 else { return .error(22) }
            guard r.x4 == 0 else { return .error(1) }
            guard let image = pathname(mib.2) else { return .error(3) }
            return image.copyOut(r)
        }
        let includeThreads = mib.1 == 0 || mib.1 & 0x10 != 0 // KERN_PROC_ALL, INC_THREAD
        let selector = mib.1 & ~0x10
        switch selector {
        case 0: guard n == 3 && mib.1 == 0 else { return .error(22) }
        case 8: break
        case 1, 2, 3, 4, 5, 6, 10, 11: guard n == 4 else { return .error(22) }
        default: return .error(2)
        }
        guard r.x4 == 0 else { return .error(1) } // read-only
        // Common libc and rc sysctls do not need a process table snapshot.
        var rows = Rows(repeating: nil)
        var peers = ThreadSlots<Thread?>(repeating: nil)
        populate(&rows, &peers, includeThreads)
        var running: Record?
        var count = 0
        for i in 0..<rows.count {
            guard let record = rows[i] else { continue }
            if record.state == .running { running = record }
            if record.matches(selector, mib.2) { count += includeThreads ? record.threadCount : 1 }
        }
        if selector == 1 && count == 0 { return .error(3) } // ESRCH
        let size = UInt64(count * Record.size)
        var written = size
        if r.x2 != 0 {
            guard let capacity = UserSpace.read(r.x3, 8, { $0.littleWord(at: 0) }) else { return .error(14) }
            written = min(capacity, size)
            if written > 0 && !UserSpace.write(r.x2, written, { bytes in
                bytes.update(repeating: 0)
                var base = 0
                for i in 0..<rows.count {
                    if base >= bytes.count { break }
                    guard let record = rows[i], record.matches(selector, mib.2) else { continue }
                    record.encode(&bytes, at: base, running: running)
                    base += Record.size
                    guard includeThreads && record.threadCount > 1 else { continue }
                    for j in 0..<peers.count {
                        if base >= bytes.count { break }
                        guard let peer = peers[j], peer.pid == record.pid else { continue }
                        var row = record
                        row.thread = peer
                        if row.state != .stopped { row.state = peer.runnable ? .runnable : .sleeping }
                        row.encode(&bytes, at: base, running: running)
                        base += Record.size
                    }
                }
            }) { return .error(14) }
        }
        guard UserSpace.write(r.x3, 8, { $0.storeWord(written, at: 0) }) else { return .error(14) }
        return written == size ? .value(0) : .error(12) // partial copy, ENOMEM
    }
}
