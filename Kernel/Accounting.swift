// Accumulate in timer ticks until the ABI boundary, including sub-microsecond
// slices. An inactive thread never owns a running timer.
struct ResourceUsage {
    var user: UInt64 = 0
    var system: UInt64 = 0
    var peak: UInt64 = 0
    var faults: UInt64 = 0
    var signals: UInt64 = 0
    var voluntary: UInt64 = 0
    var involuntary: UInt64 = 0

    mutating func add(_ other: ResourceUsage) {
        user &+= other.user
        system &+= other.system
        peak = max(peak, other.peak)
        faults &+= other.faults
        signals &+= other.signals
        voluntary &+= other.voluntary
        involuntary &+= other.involuntary
    }

    var snapshot: ProcessInfo.Usage {
        let hz = SystemInfo.frequency
        func micros(_ ticks: UInt64) -> UInt64 {
            if hz == 0 { return 0 }
            return (ticks / hz) &* 1_000_000 &+ (ticks % hz) * 1_000_000 / hz
        }
        return ProcessInfo.Usage(userUS: micros(user), systemUS: micros(system),
                                 maxRSS: peak / 1024, faults: faults, signals: signals,
                                 voluntary: voluntary, involuntary: involuntary)
    }

    func store(_ bytes: inout MutableSpan<UInt8>, at offset: Int) {
        snapshot.encode { bytes.put(offset + $0, $1) }
    }

    func copyOut(_ address: UInt64, children: ResourceUsage? = nil) -> Bool {
        UserSpace.write(address, children == nil ? 144 : 288) { bytes in
            bytes.update(repeating: 0)
            store(&bytes, at: 0)
            children?.store(&bytes, at: 144)
        }
    }
}

extension Filesystem.KernelLog {
    // FreeBSD kern_acct.c stores positive, truncated IEEE binary32
    // microseconds. Use integer arithmetic without touching FP state.
    private static func encodedTime(_ ticks: UInt64, hz: UInt64) -> UInt64 {
        let seconds = min(ticks / hz, (UInt64.max - 999_999) / 1_000_000)
        let value = seconds * 1_000_000 + ticks % hz * 1_000_000 / hz
        if value == 0 { return 0 }
        let power = 63 - value.leadingZeroBitCount
        let fraction = power > 23 ? value >> (power - 23) : value << (23 - power)
        return UInt64(127 + power) << 23 | (fraction & 0x7f_ffff)
    }

    func record(_ p: borrowing Process, usage: ResourceUsage, start: UInt64,
                forked: Bool, status: UInt16) {
        guard enabled else { return }
        let now = clock_ticks(), hz = SystemInfo.frequency
        guard now >= start, let wall = SystemInfo.wall.at(now) else { return }
        let elapsed = now - start
        let borrow: UInt64 = wall.nanos < elapsed % hz * 1_000_000_000 / hz ? 1 : 0
        // sys/acct.h acctv3 on both LP64 targets. Integral RSS and
        // block I/O are untracked in rusage and stay zero here too.
        var row = InlineArray<80, UInt8>(repeating: 0)
        var bytes = row.mutableSpan
        bytes[1] = 3
        bytes.put(2, 80, width: 2)
        for i in 0..<16 { bytes[4 + i] = p.info.name[i] }
        bytes.put(20, Self.encodedTime(usage.user, hz: hz), width: 4)
        bytes.put(24, Self.encodedTime(usage.system, hz: hz), width: 4)
        bytes.put(28, Self.encodedTime(elapsed, hz: hz), width: 4)
        bytes.put(32, wall.seconds &- (elapsed / hz) &- borrow)
        bytes.put(40, p.credentials.realUID, width: 4)
        bytes.put(44, p.credentials.realGID, width: 4)
        bytes.put(56, p.fs.controllingTTY?.device ?? .max)
        bytes.put(68, 80, width: 2)
        bytes[72] = 0x20 | (forked ? 1 : 0) | (status & 0x7f == 0 ? 0 : 0x10)
        _ = append(row.span)
    }
}

// wait4 is the older interface. Its implicit WEXITED and WTRAPPED and its
// negative process-group selectors are normalized before matching children.
struct WaitRequest {
    let type: UInt32
    let id: UInt64
    let options: UInt32
    let status: UInt64
    let usage: UInt64
    let info: UInt64
    let extended: Bool

    init?(_ r: UserFrame, group: UInt64) {
        var selector: UInt32
        var target: UInt64
        extended = r.x8 == 532
        if extended {
            selector = UInt32(truncatingIfNeeded: r.x0)
            target = r.x1 & 0xffff_ffff
            status = r.x2
            options = UInt32(truncatingIfNeeded: r.x3)
            usage = r.x4
            info = r.x5
        } else {
            let pid = Int64(Int32(truncatingIfNeeded: r.x0))
            selector = pid == -1 ? 7 : (pid < 0 ? 2 : 0)
            target = UInt64(pid.magnitude)
            status = r.x1
            options = UInt32(truncatingIfNeeded: r.x2) | 0x30
            usage = r.x3
            info = 0
        }
        guard options & ~0x8000_003f == 0, options & 0x36 != 0 else { return nil }
        if target == 0 && (selector == 0 || selector == 2) {
            selector = 2
            target = group
        }
        type = selector
        id = target
    }

    func matches(_ child: borrowing Process) -> Bool {
        if options & 0x8000_0000 != 0 { return false } // No Linux clone tasks
        switch type {
        case 0: return id == child.pid
        case 2: return id == child.group
        case 3: return id == child.session
        case 5: return id == child.uid
        case 6: return id == child.credentials.groups.effective
        case 7: return true
        case 12: return id == child.jid
        default: return false
        }
    }

    // FreeBSD 15.2 fills siginfo before testing for a reportable event.
    // A zero return leaves the caller's status and resource buffers intact.
    func noEvent(pid: UInt64, uid: UInt64) -> ResultCode? {
        guard options & 1 != 0 else { return nil }
        if info != 0 && !UserSpace.write(info, 80, { bytes in
            bytes.update(repeating: 0)
            bytes.put(0, 20, width: 4) // SIGCHLD
            bytes.put(8, 1, width: 4) // CLD_EXITED
            bytes.put(12, pid, width: 4)
            bytes.put(16, uid, width: 4)
        }) { return .error(14) }
        return .value(0)
    }

    func report(_ child: borrowing Process, code: UInt16, exited: Bool, exitValue: UInt32,
                total: ResourceUsage, children: ResourceUsage, trapped: Bool = false) -> ResultCode {
        let pid = child.pid, uid = child.uid
        if status != 0 && !UserSpace.write(status, 4, { $0.put(0, UInt64(code), width: 4) }) {
            return .error(14)
        }
        if usage != 0 && !total.copyOut(usage, children: extended ? children : nil) { return .error(14) }
        if info != 0 && !UserSpace.write(info, 80, { bytes in
            bytes.update(repeating: 0)
            bytes.put(0, 20, width: 4) // SIGCHLD
            bytes.put(12, pid, width: 4)
            bytes.put(16, uid, width: 4)
            let reason: UInt64
            let detail: UInt64
            if !exited {
                reason = trapped ? 4 : (code == 19 ? 6 : 5) // CLD_TRAPPED, CLD_CONTINUED, CLD_STOPPED
                detail = code == 19 ? 19 : UInt64(code >> 8)
            } else if code & 127 != 0 {
                reason = 2 // CLD_KILLED
                detail = UInt64(code & 127)
            } else {
                reason = 1 // CLD_EXITED. Unlike wait status, keep all 32 bits.
                detail = UInt64(exitValue)
            }
            bytes.put(8, reason, width: 4)
            bytes.put(20, detail, width: 4)
        }) { return .error(14) }
        return .value(pid)
    }
}
