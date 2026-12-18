// Process interval timers use absolute deadlines in the selected clock:
// wall ticks for REAL, user ticks for VIRTUAL, user + system ticks for PROF.
// Exec preserves the timers. Fork creates a disarmed set.
struct IntervalTimer {
    private(set) var deadline: UInt64?
    private var interval: UInt64 = 0

    private static func ticks(_ data: Span<UInt8>, _ offset: Int, _ hz: UInt64) -> UInt64? {
        let sec = data.littleWord(at: offset), usec = data.littleWord(at: offset + 8)
        guard sec <= UInt64(Int32.max / 2), usec < 1_000_000 else { return nil }
        // Round positive fractions up to a hardware tick. The clock and
        // seconds bounds guarantee all intermediate products fit.
        return sec * hz + (usec * hz + 999_999) / 1_000_000
    }

    mutating func call(_ r: UserFrame, now: UInt64, hz: UInt64) -> ResultCode {
        let kind = r.x0 & 0xffff_ffff
        guard hz >= 1000 && hz <= 16_000_000_000 else { return .error(5) }
        // kern_setitimer rounds nonzero CPU timers up to at least one
        // profiling tick (1 ms). Do not shorten longer intervals.
        let minimum = kind == 0 ? 0 : (hz + 999) / 1000
        let previous = interval
        let remaining = max(deadline ?? now, now) - now
        let out = r.x8 == 86 ? r.x1 : r.x2
        if r.x8 == 83 && r.x1 != 0 {
            guard let (duration, period) = UserSpace.read(r.x1, 32, {
                (Self.ticks($0, 16, hz), Self.ticks($0, 0, hz))
            }) else { return .error(14) }
            guard let duration, duration <= UInt64.max - now else { return .error(22) }
            if duration == 0 {
                deadline = nil
                interval = 0
            } else {
                guard let period, minimum <= UInt64.max - now else { return .error(22) }
                deadline = now + max(duration, minimum)
                interval = period == 0 ? 0 : max(period, minimum)
            }
            if out == 0 { return .value(0) }
        }
        return UserSpace.write(out, 32) { bytes in
            bytes.storeWord(previous / hz, at: 0)
            bytes.storeWord((previous % hz) * 1_000_000 / hz, at: 8)
            bytes.storeWord(remaining / hz, at: 16)
            bytes.storeWord((remaining % hz) * 1_000_000 / hz, at: 24)
        } ? .value(0) : .error(14)
    }

    // Standard signals coalesce. Advance past missed periods without
    // accumulating the time spent servicing previous expirations.
    mutating func expire(_ now: UInt64) -> Bool {
        guard let due = deadline, now >= due else { return false }
        if interval == 0 { deadline = nil }
        else {
            let delta = interval - (now - due) % interval
            deadline = delta <= UInt64.max - now ? now + delta : nil
        }
        return true
    }
}
