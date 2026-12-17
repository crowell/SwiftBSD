// The scheduler runs one child synchronously. Each child owns a snapshot of
// its suspended ancestors. No kernel pointers or Swift layouts cross the ABI.
struct ProcessInfo {
    typealias Terminal = (device: UInt64, foreground: UInt64)
    private typealias Command = InlineArray<20, UInt8> // COMMLEN + NUL
    private struct Record {
        var pid: UInt64 = 0, ppid: UInt64 = 0, uid: UInt64 = 0
        var group: UInt64 = 0, session: UInt64 = 0
        var tty: Terminal?
        var command = Command(repeating: 0)

        func matches(_ selector: UInt64, _ argument: UInt64) -> Bool {
            switch selector {
            case 0, 8: return true              // ALL, PROC
            case 1: return pid == argument      // PID
            case 2: return group == argument    // PGRP
            case 3: return session == argument  // SESSION
            case 4: return tty?.device == argument // TTY
            // This kernel's effective, real and saved user and group IDs agree.
            case 5, 6, 10, 11: return uid == argument
            default: return false
            }
        }

        // FreeBSD 15.2 sys/user.h, struct kinfo_proc on LP64 arm64 and amd64.
        // Untracked accounting, signal detail and padding stay zero.
        static let size = 1088
        func encode(_ bytes: inout MutableSpan<UInt8>, at base: Int, sleeping: Bool) {
            func put(_ index: Int, _ value: UInt64, _ width: Int = 4) {
                for i in 0..<width where base + index + i < bytes.count {
                    bytes[base + index + i] = UInt8(truncatingIfNeeded: value >> (i * 8))
                }
            }
            put(0, UInt64(Self.size))
            put(72, pid)
            put(76, ppid)
            put(80, group)
            put(84, tty?.foreground ?? 0)
            put(88, session)
            if tty != nil { put(92, session) } // ki_tsid
            put(100, tty?.device ?? .max) // ki_tdev_freebsd11
            for i in 0..<5 { put(168 + i * 4, uid) }
            put(188, 1, 2)     // one credential group
            put(192, uid)
            put(368, 0x10000000 | (tty == nil ? 0 : 2)) // P_INMEM, P_CONTROLT
            put(376, (pid == session ? 2 : 0) | (tty == nil ? 0 : 1)) // KI_SLEADER, KI_CTTY
            put(388, sleeping ? 3 : 2, 1) // SSLEEP, SRUN
            if sleeping { put(392, .max, 1) } // NOCPU_OLD
            for i in 0..<command.count where base + 447 + i < bytes.count {
                bytes[base + 447 + i] = command[i]
            }
            put(560, tty?.device ?? .max, 8) // ki_tdev or NODEV
            if sleeping { put(568, .max) } // NOCPU
            put(596, 1)        // ki_numthreads
            put(600, pid)      // thr_self
            put(1072, 1)       // PS_INMEM
        }
    }

    private var name = Command(repeating: 0)
    private var parents = InlineArray<2, Record>(repeating: Record())
    private var depth = 0

    mutating func rename(_ path: Span<UInt8>) {
        var start = 0
        for i in 0..<path.count where path[i] == 47 { start = i + 1 }
        name = Command(repeating: 0)
        for i in 0..<min(name.count - 1, path.count - start) { name[i] = path[start + i] }
    }

    mutating func pushParent(pid: UInt64, ppid: UInt64, uid: UInt64, group: UInt64,
                             session: UInt64, tty: Terminal? = nil) {
        precondition(depth < parents.count) // UserSpace.maximumDepth
        parents[depth] = Record(pid: pid, ppid: ppid, uid: uid, group: group, session: session,
                                tty: tty, command: name)
        depth += 1
    }

    func call(_ r: UserFrame, pid: UInt64, ppid: UInt64, uid: UInt64,
              group: UInt64, session: UInt64, tty: Terminal? = nil) -> ResultCode? {
        guard r.x8 == 202 else { return nil } // __sysctl
        let n = r.x1 & 0xffff_ffff
        guard n == 3 || n == 4 else { return nil }
        guard let mib = UserSpace.read(r.x0, n * 4, { bytes in
            (bytes.littleWord(at: 0), bytes.littleWord(at: 4) >> 32,
             n == 4 ? bytes.littleWord(at: 8) >> 32 : 0)
        }) else { return .error(14) }
        guard mib.0 == (14 << 32 | 1) else { return nil } // CTL_KERN, KERN_PROC
        // One thread per process. The INC_THREAD variants select the same rows.
        let selector = mib.1 & ~0x10
        switch selector {
        case 0: guard n == 3 && mib.1 == 0 else { return .error(22) }
        case 8: break
        case 1, 2, 3, 4, 5, 6, 10, 11: guard n == 4 else { return .error(22) }
        default: return .error(2)
        }
        guard r.x4 == 0 else { return .error(1) } // read-only
        let current = Record(pid: pid, ppid: ppid, uid: uid, group: group, session: session,
                             tty: tty, command: name)
        var matches = InlineArray<3, Int>(repeating: 0)
        var count = 0
        for i in 0...depth {
            let record = i == depth ? current : parents[i]
            if record.matches(selector, mib.2) {
                matches[count] = i
                count += 1
            }
        }
        if selector == 1 && count == 0 { return .error(3) } // ESRCH
        let size = UInt64(count * Record.size)
        var written = size
        if r.x2 != 0 {
            guard let capacity = UserSpace.read(r.x3, 8, { $0.littleWord(at: 0) }) else { return .error(14) }
            written = min(capacity, size)
            if written > 0 && !UserSpace.write(r.x2, written, { bytes in
                bytes.update(repeating: 0)
                for i in 0..<count where i * Record.size < bytes.count {
                    let index = matches[i]
                    let record = index == depth ? current : parents[index]
                    record.encode(&bytes, at: i * Record.size, sleeping: index != depth)
                }
            }) { return .error(14) }
        }
        guard UserSpace.write(r.x3, 8, { $0.storeWord(written, at: 0) }) else { return .error(14) }
        return written == size ? .value(0) : .error(12) // partial copy, ENOMEM
    }
}
