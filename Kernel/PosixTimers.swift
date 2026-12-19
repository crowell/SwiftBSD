// FreeBSD kern_time.c. IDs 0...2 belong to setitimer. Each process owns
// the remaining 29, including a single pending notification per timer.
struct PosixTimers {
    private struct Timer {
        let realtime: Bool
        let signal: UInt32
        let target: UInt32?
        let value: UInt64
        var due = FileTime()
        var wall = false
        var period = FileTime()
        var lastOverrun: UInt64 = 0
    }

    struct Event {
        let id, signal: UInt32
        let target: UInt32?
        let value, count: UInt64
    }

    private var timers = PosixTimerSlots<Timer?>(repeating: nil)
    private var used: UInt32 = 0
    private(set) var active: UInt32 = 0
    var allocated: Bool { used != 0 }

    private static func now(_ wall: Bool) -> FileTime {
        if wall { return FileTime.now ?? FileTime(seconds: UInt64(Int64.max)) }
        let ticks = SystemInfo.monotonicTicks, hz = SystemInfo.frequency
        return FileTime(seconds: ticks / hz, nanos: (ticks % hz) * 1_000_000_000 / hz)
    }

    private mutating func create(_ r: UserFrame) -> ResultCode {
        var notify: UInt64 = 1, signal: UInt64 = 14, thread: UInt64 = 0
        let id = (~(used | 7)).trailingZeroBitCount
        var value = UInt64(id)
        if r.x1 != 0 {
            guard let (header, payload, tid) = UserSpace.read(r.x1, 80, {
                ($0.littleWord(at: 0), $0.littleWord(at: 8), $0.littleWord(at: 16))
            }) else { return .error(14) }
            notify = header & 0xffff_ffff
            signal = notify == 0 ? 0 : header >> 32
            value = payload
            thread = tid & 0xffff_ffff
        }
        let clock = r.x0 & 0xffff_ffff
        switch clock {
        case 0:
            guard SystemInfo.realtime != nil else { return .error(5) }
        case 4: break
        default: return .error(22)
        }
        guard notify == 0 || ((notify == 1 || notify == 4) && (1...128).contains(signal)) else {
            return .error(22)
        }
        guard id < timers.count else { return .error(35) }
        guard UserSpace.write(r.x2, 4, { $0.put(0, UInt64(id), width: 4) }) else { return .error(14) }
        timers[id] = Timer(realtime: clock == 0, signal: UInt32(signal),
                           target: notify == 4 ? UInt32(thread) : nil, value: value)
        used |= 1 << id
        return .value(0)
    }

    // itimespecfix rejects time spans beyond a 64-bit nanosecond count.
    // The FreeBSD GENERIC tick minimum is one millisecond.
    private static func fix(_ time: FileTime) -> FileTime? {
        guard time.valid, time.seconds <= (UInt64.max - time.nanos) / 1_000_000_000 else { return nil }
        if time.seconds == 0 && !time.zero { return FileTime(nanos: max(1_000_000, time.nanos)) }
        return time
    }

    mutating func call(_ r: UserFrame) -> ResultCode {
        guard (1000...16_000_000_000).contains(SystemInfo.frequency) else { return .error(5) }
        if r.x8 == 235 { return create(r) }
        let id = Int(r.x0 & 0xffff_ffff)
        var spec: (FileTime, FileTime)?
        if r.x8 == 237 {
            spec = UserSpace.read(r.x2, 32) {
                (FileTime(seconds: $0.littleWord(at: 0), nanos: $0.littleWord(at: 8)),
                 FileTime(seconds: $0.littleWord(at: 16), nanos: $0.littleWord(at: 24)))
            }
            if spec == nil { return .error(14) }
        }
        guard id < timers.count, var timer = timers[id] else { return .error(22) }
        if r.x8 == 236 {
            timers[id] = nil
            used &= ~(1 << id)
            active &= ~(1 << id)
            return .value(0)
        }
        if r.x8 == 239 { return .value(timer.lastOverrun) }
        let now = Self.now(timer.wall)
        let period = timer.period
        var remaining = timer.due.since(now)
        if remaining.zero && !timer.due.zero { remaining.nanos = 1 }
        let output = spec == nil ? r.x1 : r.x3
        if let (interval, requested) = spec {
            guard let value = Self.fix(requested) else { return .error(22) }
            if value.zero {
                timer.period = FileTime()
                timer.due = FileTime()
                active &= ~(1 << id)
            } else {
                guard let interval = Self.fix(interval) else { return .error(22) }
                timer.period = interval
                timer.wall = timer.realtime && r.x1 & 1 != 0
                timer.due = r.x1 & 1 == 0 ? Self.now(false).plus(value) : value
                active |= 1 << id
            }
            timers[id] = timer
            if output == 0 { return .value(0) }
        }
        return UserSpace.write(output, 32) { bytes in
            period.store(&bytes, at: 0)
            remaining.store(&bytes, at: 16)
        } ? .value(0) : .error(14)
    }

    mutating func accept(_ id: UInt32, overrun: UInt64) {
        timers[Int(id)]?.lastOverrun = overrun
    }

    // SIGEV_THREAD_ID loses its target if the thread exits.
    mutating func disarm(_ id: UInt32) {
        active &= ~(1 << id)
        timers[Int(id)]?.due = FileTime()
        timers[Int(id)]?.period = FileTime()
    }

    // Advance directly to the next period. The signal queue accounts for
    // repeated overruns until a handler or sigwait accepts the notification.
    mutating func expire(_ id: Int, ticks: UInt64, earliest: inout UInt64?) -> Event? {
        guard var timer = timers[id], !timer.due.zero else { return nil }
        let now = Self.now(timer.wall)
        var count: UInt64 = 0
        if timer.due.since(now).zero {
            count = 1
            if timer.period.zero {
                active &= ~(1 << id)
                timer.due = FileTime()
            } else {
                let elapsed = now.since(timer.due).ticks(1_000_000_000)
                let period = timer.period.ticks(1_000_000_000)
                count += elapsed / period
                let late = elapsed % period
                let offset = FileTime(seconds: late / 1_000_000_000, nanos: late % 1_000_000_000)
                timer.due = now.plus(timer.period.since(offset))
            }
            timers[id] = timer
        }
        if timer.wall && !timer.due.zero {
            let deadline = SystemInfo.realtimeDeadline(timer.due.seconds, timer.due.nanos) ?? .max
            earliest = min(earliest ?? .max, deadline)
        } else if !timer.due.zero {
            let delay = timer.due.since(now).ticks(SystemInfo.frequency)
            earliest = min(earliest ?? .max, ticks + min(delay, UInt64.max - ticks))
        }
        guard count > 0, timer.signal != 0 else { return nil }
        return Event(id: UInt32(id), signal: timer.signal, target: timer.target,
                     value: timer.value, count: count)
    }
}
