// FreeBSD 15.2 sys/kern/sys_timerfd.c. Preserve nanoseconds even on a
// slower hardware counter. Only a scheduler deadline rounds up to ticks.
private extension FileTime {
    var zero: Bool { seconds == 0 && nanos == 0 }
    var valid: Bool { seconds <= Int64.max && nanos < 1_000_000_000 }

    // At most one operand is a user duration (<= INT64_MAX seconds).
    // The other is bounded by the 64-bit counter and the boot epoch.
    func plus(_ delta: Self) -> Self {
        let n = nanos + delta.nanos
        return Self(seconds: seconds + delta.seconds + n / 1_000_000_000, nanos: n % 1_000_000_000)
    }

    func since(_ earlier: Self) -> Self {
        if before(earlier) { return Self() }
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
    let epoch: UInt64
    private var times = FileTimes()
    private var expiration: FileTime?
    private var interval = FileTime()
    private var count: UInt64 = 0
    private var revision: UInt64 = 0

    init(inode: UInt64, uid: UInt64, gid: UInt64, epoch: UInt64) {
        self.inode = inode
        self.uid = uid
        self.gid = gid
        self.epoch = epoch
        if let now = FileTime.now { times.birth = now }
    }

    private var now: FileTime {
        let ticks = SystemInfo.monotonicTicks, hz = SystemInfo.frequency
        return FileTime(seconds: epoch + ticks / hz, nanos: ticks % hz * 1_000_000_000 / hz)
    }

    // Advance directly to the first period strictly after now. Preserve
    // the phase even if the process slept through millions of periods.
    private mutating func refresh(_ time: FileTime) {
        guard let due = expiration, !time.before(due) else { return }
        revision &+= 1
        count &+= 1
        guard !interval.zero else { expiration = nil; return }
        let elapsed = time.since(due).ticks(1_000_000_000)
        let period = interval.ticks(1_000_000_000)
        count &+= elapsed / period
        let extra = elapsed % period
        let remainder = FileTime(seconds: extra / 1_000_000_000, nanos: extra % 1_000_000_000)
        expiration = time.plus(interval.since(remainder))
    }

    mutating func sample() -> Sample {
        let time = now
        refresh(time)
        var deadline: UInt64?
        if let expiration {
            let ticks = clock_ticks()
            let delay = expiration.since(time).ticks(SystemInfo.frequency)
            deadline = ticks + min(delay, UInt64.max - ticks)
        }
        return Sample(count: count, revision: revision, deadline: deadline)
    }

    mutating func consume() -> UInt64 {
        refresh(now)
        if let time = FileTime.now { times.access = time }
        defer { count = 0 }
        return count
    }

    mutating func control(_ set: Spec?, absolute: Bool, output: UInt64) -> ResultCode {
        let time = now
        refresh(time)
        let previous = interval
        let remaining = expiration?.since(time) ?? FileTime()
        if let set {
            interval = set.interval
            // CLOCK_REALTIME has a fixed epoch. The kernel rejects wall
            // clock changes, so CANCEL_ON_SET has no discontinuity to report.
            expiration = set.value.zero ? nil : absolute ? set.value : time.plus(set.value)
            count = 0
            revision &+= 1
            if let when = FileTime.now { times.touch(when) }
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
