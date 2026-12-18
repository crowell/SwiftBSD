// FreeBSD 15.2 sys/kern/sys_timerfd.c. Preserve nanoseconds even on a
// slower hardware counter. Only a scheduler deadline rounds up to ticks.
extension FileTime {
    var zero: Bool { seconds == 0 && nanos == 0 }
    var valid: Bool { seconds <= Int64.max && nanos < 1_000_000_000 }

    // At most one operand is a user duration (<= INT64_MAX seconds).
    // The other is bounded by the 64-bit counter and the boot epoch.
    func plus(_ delta: Self) -> Self {
        let n = nanos + delta.nanos
        return Self(seconds: seconds + delta.seconds + n / 1_000_000_000, nanos: n % 1_000_000_000)
    }

    func since(_ earlier: Self) -> Self {
        if seconds < earlier.seconds || (seconds == earlier.seconds && nanos < earlier.nanos) { return Self() }
        let borrow: UInt64 = nanos < earlier.nanos ? 1 : 0
        return Self(seconds: seconds - earlier.seconds - borrow,
                    nanos: nanos + borrow * 1_000_000_000 - earlier.nanos)
    }

    func ticks(_ hz: UInt64) -> UInt64 {
        let fraction = (nanos * hz + 999_999_999) / 1_000_000_000
        guard seconds <= (UInt64.max - fraction) / hz else { return .max }
        return seconds * hz + fraction
    }
}

struct TimerFD {
    struct Spec {
        let interval: FileTime
        let value: FileTime
        var valid: Bool { interval.valid && value.valid }
    }
    struct Sample {
        let count: UInt64
        let revision: UInt64
        let deadline: UInt64?
    }

    let inode: UInt64
    let uid, gid: UInt64
    private let realtime: Bool
    private var wall = false
    private var notifyJump = false
    private var cancelOnSet = false
    // sys_timerfd.c sets TFD_READ after reporting a clock jump. In that
    // state poll and kevent suppress readiness until the next read or arm.
    private enum Jump { case none, cancelled, zeroRead, read }
    private var jump = Jump.none
    private var times = FileTimes()
    private var expiration: FileTime?
    private var interval = FileTime()
    private var count: UInt64 = 0
    private var revision: UInt64 = 0

    init(inode: UInt64, uid: UInt64, gid: UInt64, realtime: Bool) {
        self.inode = inode
        self.uid = uid
        self.gid = gid
        self.realtime = realtime
        if let now = FileTime.now { times.birth = now }
    }

    private var now: FileTime {
        if wall { return FileTime.now ?? FileTime(seconds: UInt64(Int64.max)) }
        let ticks = SystemInfo.monotonicTicks, hz = SystemInfo.frequency
        return FileTime(seconds: ticks / hz, nanos: ticks % hz * 1_000_000_000 / hz)
    }

    mutating func jump(from old: FileTime, to new: FileTime) {
        guard notifyJump else { return }
        refresh(wall ? old : now)
        guard expiration != nil else { return }
        if cancelOnSet { jump = .cancelled }
        else if new.before(old) { jump = .zeroRead }
        revision &+= 1
    }

    // Advance directly to the first period strictly after now. Preserve
    // the phase even if the process slept through millions of periods.
    private mutating func refresh(_ time: FileTime) {
        guard let due = expiration, due.since(time).zero else { return }
        revision &+= 1
        if count < .max { count += 1 }
        guard !interval.zero else { expiration = nil; return }
        let elapsed = time.since(due).ticks(1_000_000_000)
        let period = interval.ticks(1_000_000_000)
        count += min(.max - count, elapsed / period)
        let extra = elapsed % period
        let remainder = FileTime(seconds: extra / 1_000_000_000, nanos: extra % 1_000_000_000)
        // Only the first absolute expiration follows clock steps. Repeats
        // retain their phase in uptime, but still receive jump notifications.
        let initial = wall
        wall = false
        expiration = (initial ? now : time).plus(interval.since(remainder))
    }

    mutating func sample() -> Sample {
        if jump == .read { return Sample(count: 0, revision: revision, deadline: nil) }
        refresh(now)
        var deadline: UInt64?
        if let expiration {
            if wall {
                deadline = SystemInfo.realtimeDeadline(expiration.seconds, expiration.nanos) ?? .max
            } else {
                let ticks = clock_ticks()
                let delay = expiration.since(now).ticks(SystemInfo.frequency)
                deadline = ticks + min(delay, UInt64.max - ticks)
            }
        }
        return Sample(count: count, revision: revision, deadline: deadline)
    }

    mutating func consume() -> ResultCode {
        refresh(now)
        if let time = FileTime.now { times.access = time }
        defer { count = 0 }
        if jump == .cancelled || jump == .zeroRead {
            defer { jump = .read }
            return jump == .cancelled ? .error(85) : .value(0)
        }
        jump = .none
        return count == 0 ? .error(35) : .value(count)
    }

    mutating func control(_ set: Spec?, absolute: Bool, cancel: Bool, output: UInt64) -> ResultCode {
        refresh(now)
        let previous = interval
        let remaining = expiration?.since(now) ?? FileTime()
        if let set {
            interval = set.interval
            wall = realtime && absolute
            notifyJump = wall
            cancelOnSet = wall && cancel
            let pending = jump
            jump = .none
            expiration = set.value.zero ? nil : absolute ? set.value : now.plus(set.value)
            count = 0
            revision &+= 1
            if let when = FileTime.now { times.touch(when) }
            if wall, !set.value.zero, pending == .cancelled { return .error(85) }
            if output == 0 { return .value(0) }
        }
        return UserSpace.write(output, 32) { data in
            previous.store(&data, at: 0)
            remaining.store(&data, at: 16)
        } ? .value(0) : .error(14)
    }

    func stat(_ address: UInt64, links: Int) -> ResultCode {
        UserSpace.write(address, 224) { data in
            data.update(repeating: 0)
            data.put(8, inode)
            data.put(16, UInt64(links))
            data.put(28, uid, width: 4)
            data.put(32, gid, width: 4)
            times.access.store(&data, at: 48)
            times.modified.store(&data, at: 64)
            times.changed.store(&data, at: 80)
            times.birth.store(&data, at: 96)
            data.put(128, 4096, width: 4)
        } ? .value(0) : .error(14)
    }
}
