#if !hasFeature(Embedded)
import Synchronization
#endif

// FreeBSD LP64 sysctls, timekeeping and scheduler counters.
struct SystemInfo {
    private struct Clock {
        let frequency: UInt64
        let epoch: UInt64?
        let ticks: UInt64

        init() {
            frequency = clock_frequency()
            #if arch(x86_64)
            epoch = readPCClock(frequency, sample: clock_rtc, counter: clock_ticks)
            #else
            epoch = clock_rtc()
            #endif
            ticks = clock_ticks()
        }
    }
    private static let clock = Clock()
    // Single writer on the boot CPU after all worker contexts have joined.
    nonisolated(unsafe) static var accounting = CPUAccounting()
    static func start() { _ = clock }
    static var frequency: UInt64 { clock.frequency }
    static var bootEpoch: UInt64? { origin?.seconds }
    static var monotonicTicks: UInt64 { clock_ticks() &- clock.ticks }

    #if FFCLOCK
    // The scheduler owns this boot's single estimate. The kernel enters
    // on one CPU with interrupts masked, so publishing the complete copy
    // serializes readers and writers without another unsafe global.
    struct FeedForwardClock {
        // FreeBSD 15.2 sys/timeffc.h on LP64: bintime, update_ffcount,
        // leapsec_next, period and two packed words of error/status/leaps.
        // Preserve every byte, including the trailing byte of padding.
        private var words = InlineArray<7, UInt64>(repeating: 0)

        init() {
            // The RTC supplies whole seconds at clock.ticks. ARM64 pairs
            // CNTVCT with CNTFRQ. x86_64 uses the CPUID/PIT calibrated TSC.
            // Match ffclock_reset_clock's even Q0.64 nominal period.
            guard let epoch = clock.epoch, frequency != 0 else { return }
            words[0] = epoch
            words[2] = clock.ticks
            words[4] = ((UInt64(1) << 63) / frequency) << 1
            words[6] = 1 // FFCLOCK_STA_UNSYNC until a daemon supplies an estimate
        }

        mutating func call(_ r: UserFrame, uid: UInt64) -> ResultCode {
            switch r.x8 {
            case 241: // ffclock_getcounter
                let counter = clock_ticks()
                guard counter != 0 else { return .error(35) } // EAGAIN
                return UserSpace.write(r.x0, 8) { $0.put(0, counter) } ? .value(0) : .error(14)
            case 242: // ffclock_setestimate
                guard uid == 0 else { return .error(1) } // PRIV_CLOCK_SETTIME before copyin
                guard let next = UserSpace.read(r.x0, 56, { input in
                    var value = InlineArray<7, UInt64>(repeating: 0)
                    for i in 0..<value.count { value[i] = input.littleWord(at: i * 8) }
                    return value
                }) else { return .error(14) }
                // The default feedback clock, scheduler, and absolute
                // deadlines remain independent of the supplied parameters.
                words = next
                return .value(0)
            case 243: // ffclock_getestimate
                return UserSpace.write(r.x0, 56) { output in
                    for i in 0..<words.count { output.put(i * 8, words[i]) }
                } ? .value(0) : .error(14)
            default: return .error(78)
            }
        }
    }
    #endif

    // Only the guest realtime clock is adjustable. Never touch the device
    // RTC or change the counter used for scheduling and resource accounting.
    // Seconds in the origin are a two's-complement time_t. Setting the wall
    // clock to zero after startup legitimately gives a negative boottime.
    struct Stamp: Sendable, Equatable {
        var seconds: UInt64
        var nanos: UInt64

        func shifted(_ micros: Int64, _ remainder: Int64 = 0) -> Stamp {
            if micros == 0 && remainder == 0 { return self }
            let n = Int64(nanos) + (micros % 1_000_000) * 1000 + remainder + 1_000_000_000
            let s = micros / 1_000_000 + n / 1_000_000_000 - 1
            return Stamp(seconds: seconds &+ UInt64(bitPattern: s), nanos: UInt64(n % 1_000_000_000))
        }
    }

    struct WallClock: Sendable {
        var base: Stamp? = clock.epoch.map { Stamp(seconds: $0, nanos: 0) }
        var correction: Int64 = 0
        var start: UInt64 = 0

        var ntp = NTP()

        // An updated NTP uncertainty bound or status alone leaves every
        // pending absolute deadline intact.
        func sameMapping(as other: WallClock) -> Bool {
            base == other.base && correction == other.correction &&
            start == other.start && ntp.rate == other.ntp.rate
        }

        private func elapsed(_ now: UInt64) -> (UInt64, UInt64) {
            let t = now - clock.ticks, origin = start - clock.ticks
            let a = (t % frequency) * 1_000_000_000 / frequency
            let b = (origin % frequency) * 1_000_000_000 / frequency
            let seconds = t / frequency - origin / frequency - (a < b ? 1 : 0)
            return (seconds, (a + 1_000_000_000 - b) % 1_000_000_000)
        }

        // Integrate FreeBSD's adjtime rates in constant time. Beyond one
        // second the rate is 5 ms/s, then 500 us/s for the final second.
        // Return whole microseconds and the rest in 1/2000 ns units so
        // adjtime and NTP can share a single sub-nanosecond rounding.
        private func progress(_ seconds: UInt64, _ nanos: UInt64) -> (Int64, Int64) {
            guard correction != 0 else { return (0, 0) }
            let amount = correction.magnitude
            let fast = (amount - min(amount, 1_000_000) + 4999) / 5000
            let fastPart = min(seconds, fast) * 5000
            let slow = seconds - min(seconds, fast)
            if slow >= (amount - fastPart + 499) / 500 { return (correction, 0) }
            let fraction = nanos * (seconds < fast ? 10 : 1)
            let done = fastPart + slow * 500 + fraction / 2_000_000
            if done >= amount { return (correction, 0) }
            let remainder = Int64(fraction % 2_000_000)
            return correction < 0 ? (-Int64(done), -remainder) : (Int64(done), remainder)
        }

        func applied(_ now: UInt64) -> Int64 {
            guard correction != 0, now > start else { return 0 }
            let (seconds, nanos) = elapsed(now)
            return progress(seconds, nanos).0
        }

        func adjusted(_ stamp: Stamp, at now: UInt64) -> Stamp {
            guard (correction != 0 || ntp.rate != 0), now > start else { return stamp }
            let (seconds, nanos) = elapsed(now)
            let (micros, remainder) = progress(seconds, nanos)
            if ntp.rate == 0 { return stamp.shifted(micros, remainder / 2000) }
            // Frequency is in 1/65536 ppm. Split whole seconds before
            // multiplying, keeping each term in Int64 even at 1000 Hz and
            // the maximum 500 ppm. Round the two rates together so a pair
            // of negative slews cannot subtract 2 ns on a single 1 ns tick.
            let whole = Int64(seconds), rate = ntp.rate
            let scaled = whole % 65536 * rate
            let drift = whole / 65536 * rate + scaled / 65536
            let units = scaled % 65536 * 1_000_000_000 + Int64(nanos) * rate + remainder * 32_768_000
            let ns = (units - (units < 0 ? 65_535_999_999 : 0)) / 65_536_000_000
            return stamp.shifted(micros).shifted(drift).shifted(ns / 1000, ns % 1000)
        }

        func at(_ now: UInt64) -> Stamp? {
            guard let base, now >= clock.ticks, (1000...16_000_000_000).contains(frequency) else { return nil }
            let t = now - clock.ticks
            let n = base.nanos + t % frequency * 1_000_000_000 / frequency
            let s = base.seconds &+ (t / frequency) &+ (n / 1_000_000_000)
            let value = adjusted(Stamp(seconds: s, nanos: n % 1_000_000_000), at: now)
            return value.seconds <= Int64.max ? value : nil
        }

        mutating func rebase(at now: UInt64, to requested: Stamp) {
            let t = now - clock.ticks
            let n = t % frequency * 1_000_000_000 / frequency
            let borrow: UInt64 = n > requested.nanos ? 1 : 0
            base = Stamp(seconds: requested.seconds &- (t / frequency) &- borrow,
                         nanos: requested.nanos + borrow * 1_000_000_000 - n)
            start = now
        }
    }

    // The single CPU enters the kernel with interrupts masked. Keep the
    // isolated mutation here. Host tests use a lock for Swift concurrency.
    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var mapping = WallClock()
    private(set) static var wall: WallClock {
        get { unsafe mapping }
        set { unsafe mapping = newValue }
    }
    #else
    private static let mapping = Mutex(WallClock())
    private(set) static var wall: WallClock {
        get { mapping.withLock { $0 } }
        set { mapping.withLock { $0 = newValue } }
    }
    #endif
    static var realtime: (seconds: UInt64, nanos: UInt64)? {
        guard let value = wall.at(clock_ticks()) else { return nil }
        return (value.seconds, value.nanos)
    }
    private static var origin: Stamp? {
        let value = wall
        return value.base.map { value.adjusted($0, at: clock_ticks()) }
    }

    // Find the first counter tick at or beyond a realtime target. An active
    // slew can change the rate twice, so bound the search by the slowest rate.
    static func realtimeDeadline(_ seconds: UInt64, _ nanos: UInt64) -> UInt64? {
        let source = wall, now = clock_ticks()
        guard let current = source.at(now) else { return nil }
        if seconds < current.seconds || (seconds == current.seconds && nanos <= current.nanos) { return now }
        let borrow: UInt64 = nanos < current.nanos ? 1 : 0
        let whole = seconds - current.seconds - borrow
        let part = (nanos + 1_000_000_000 * borrow - current.nanos) * frequency
        let fraction = (part + 999_999_999) / 1_000_000_000
        guard fraction <= UInt64.max - now, whole <= (UInt64.max - now - fraction) / frequency else { return nil }
        let duration = whole * frequency + fraction
        if source.ntp.rate == 0 && source.applied(now) == source.correction { return now + duration }
        var low = now, high = now + duration
        high += min(UInt64.max - high, duration / 100 + frequency / 1000)
        while low < high {
            let mid = low + (high - low) / 2
            guard let sample = source.at(mid) else { high = mid; continue }
            if sample.seconds < seconds || (sample.seconds == seconds && sample.nanos < nanos) { low = mid + 1 }
            else { high = mid }
        }
        guard let sample = source.at(high),
              sample.seconds > seconds || sample.seconds == seconds && sample.nanos >= nanos else { return nil }
        return high
    }

    private static func readTime(_ pointer: UInt64) -> Stamp? {
        UserSpace.read(pointer, 16) { Stamp(seconds: $0.littleWord(at: 0), nanos: $0.littleWord(at: 8)) }
    }

    private static func adjust(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let input = r.x0 == 0 ? nil : readTime(r.x0)
        if r.x0 != 0 && input == nil { return .error(14) }
        if input != nil && uid != 0 { return .error(1) }
        let now = clock_ticks()
        var value = wall
        guard let current = value.at(now) else { return .error(5) }
        let left = value.correction - value.applied(now)
        if let input {
            let (seconds, overflow) = Int64(bitPattern: input.seconds).multipliedReportingOverflow(by: 1_000_000)
            let (change, invalid) = seconds.addingReportingOverflow(Int64(bitPattern: input.nanos))
            guard !overflow, !invalid else { return .error(22) }
            value.rebase(at: now, to: current)
            value.correction = change
            wall = value
        }
        if r.x1 != 0 {
            let old = Stamp(seconds: 0, nanos: 0).shifted(left)
            guard UserSpace.write(r.x1, 16, { bytes in
                for i in 0..<8 {
                    bytes[i] = UInt8(truncatingIfNeeded: old.seconds >> (8 * i))
                    bytes[i + 8] = UInt8(truncatingIfNeeded: (old.nanos / 1000) >> (8 * i))
                }
            }) else { return .error(14) }
        }
        return .value(0)
    }

    private static func setTime(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let posix = r.x8 == 233
        let input = !posix && r.x0 == 0 ? nil : readTime(posix ? r.x1 : r.x0)
        if input == nil && (posix || r.x0 != 0) { return .error(14) }
        // FreeBSD copies in the obsolete timezone field but does not use it.
        if !posix && r.x1 != 0 && UserSpace.read(r.x1, 8, { _ in true }) == nil { return .error(14) }
        guard uid == 0 else { return .error(1) }
        guard var input else { return .value(0) }
        if posix {
            guard r.x0 & 0xffff_ffff == 0, input.seconds <= 8000 * 365 * 86400,
                  input.nanos < 1_000_000_000 else { return .error(22) }
            input.nanos = input.nanos / 1000 * 1000 // kern_clock_settime converts to timeval
        } else {
            guard input.seconds <= Int64.max, input.nanos < 1_000_000 else { return .error(22) }
            input.nanos *= 1000
        }
        let now = clock_ticks()
        guard now >= clock.ticks, (1000...16_000_000_000).contains(frequency) else { return .error(5) }
        var value = wall
        value.correction -= value.applied(now)
        value.rebase(at: now, to: input)
        wall = value
        return .value(0)
    }

    // The platform retries the hardware generator and uses zero to report
    // failure. Callers must propagate the failure instead of supplying a seed.
    static func random(_ bytes: inout MutableSpan<UInt8>) -> Bool {
        var bits: UInt64 = 0
        for i in 0..<bytes.count {
            if i % 8 == 0 {
                bits = cpu_random()
                if bits == 0 { return false }
            }
            bytes[i] = UInt8(truncatingIfNeeded: bits)
            bits >>= 8
        }
        return true
    }

    // The PC RTC is in UTC. Decode both binary and BCD, 12 and 24 hour mode.
    static func unixSeconds(_ cmos: UInt64) -> UInt64? {
        let status = cmos >> 56
        func number(_ shift: Int) -> Int {
            let v = Int(cmos >> shift & (shift == 16 ? 127 : 255))
            if status & 4 != 0 { return v }
            guard v & 15 <= 9, v >> 4 <= 9 else { return -1 }
            return (v >> 4) * 10 + (v & 15)
        }
        let second = number(0), minute = number(8), day = number(24)
        let month = number(32), year = number(40), century = number(48)
        var hour = number(16)
        if status & 2 == 0 {
            guard (1...12).contains(hour) else { return nil }
            hour = hour % 12 + (cmos & 0x800000 == 0 ? 0 : 12)
        }
        guard (0..<60).contains(second), (0..<60).contains(minute), (0..<24).contains(hour),
              (1...12).contains(month), (0...99).contains(year) else { return nil }
        let era = (19...99).contains(century) ? century : (year < 70 ? 20 : 19)
        let y = era * 100 + year
        guard y >= 1970 else { return nil }
        func leapDays(_ year: Int) -> Int { year / 4 - year / 100 + year / 400 }
        let february = 28 + leapDays(y) - leapDays(y - 1)
        let days: InlineArray<12, Int> = [31, february, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day >= 1, day <= days[month - 1] else { return nil }
        var elapsed = (y - 1970) * 365 + leapDays(y - 1) - leapDays(1969) + day - 1
        for i in 0..<(month - 1) { elapsed += days[i] }
        return UInt64(((elapsed * 24 + hour) * 60 + minute) * 60 + second)
    }

    // A CMOS update can outlast thousands of polls. Bound startup by the
    // calibrated TSC (100 ms), with an independent limit for a stalled TSC.
    // Reject busy, torn and undecodable samples without caching a transient
    // failure as the wall-clock origin. Never manufacture an epoch.
    static func readPCClock(_ hz: UInt64, sample: () -> UInt64, counter: () -> UInt64) -> UInt64? {
        guard (1000...16_000_000_000).contains(hz) else { return nil }
        let start = counter(), timeout = hz / 10
        var previous: UInt64 = 0
        for _ in 0..<1_000_000 {
            let current = sample()
            if current != 0, current == previous, let seconds = unixSeconds(current) { return seconds }
            previous = current
            if counter() &- start >= timeout { break }
        }
        return nil
    }

    // uuidgen(2) returns native-endian struct uuid records. One instance
    // belongs to the scheduler, shared across fork and exec on this CPU.
    // A per-boot multicast node avoids depending on a network interface.
    struct UUIDGenerator {
        private var identity: UInt64?
        private var next: UInt64 = 0

        mutating func generate(_ address: UInt64, count: UInt64) -> ResultCode {
            guard count > 0 && count <= 2048 else { return .error(22) }
            guard let sample = SystemInfo.realtime else { return .error(5) }
            if identity == nil {
                let bits = cpu_random()
                guard bits != 0 else { return .error(5) }
                // RFC variant in byte 8, multicast bit in byte 10.
                identity = (bits & ~UInt64(0xc0)) | 0x10080
            }
            guard let node = identity else { return .error(5) }
            let now = 0x01b2_1dd2_1381_4000 &+ sample.seconds &* 10_000_000 &+ sample.nanos / 100
            // Keep batches disjoint even if the counter hasn't advanced.
            let first = max(next, now & 0x0fff_ffff_ffff_ffff)
            guard first + count <= 1 << 60 else { return .error(5) }
            guard UserSpace.write(address, count * 16, { bytes in
                for i in 0..<Int(count) {
                    let stamp = (first + UInt64(i)) | (1 << 60)
                    for j in 0..<8 {
                        bytes[16 * i + j] = UInt8(truncatingIfNeeded: stamp >> (8 * j))
                        bytes[16 * i + 8 + j] = UInt8(truncatingIfNeeded: node >> (8 * j))
                    }
                }
            }) else { return .error(14) }
            next = first + count
            return .value(0)
        }
    }

    private static func store(_ address: UInt64, _ value: UInt64, _ size: UInt64 = 8) -> Bool {
        UserSpace.write(address, size) { bytes in
            for i in 0..<bytes.count { bytes[i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
    }

    private static func time(_ r: UserFrame) -> ResultCode {
        let timeval = r.x8 == 116
        let id = timeval ? 0 : r.x0 & 0xffff_ffff
        let out = timeval ? r.x0 : r.x1
        if r.x8 == 234 && out == 0 { return .value(0) }
        let wall: Bool
        switch id {
        case 0, 9, 10, 13: wall = true
        case 4, 5, 7, 8, 11, 12: wall = false
        default: return .error(22)
        }
        let hz = clock.frequency
        guard hz >= 1000, hz <= 16_000_000_000 else { return .error(5) }
        if !timeval || out != 0 {
            var seconds: UInt64 = 0, fraction: UInt64 = 0
            if r.x8 == 234 { // clock_getres
                if id == 13 { seconds = 1 } else { fraction = 1_000_000_000 / hz + 1 }
            } else {
                let now = clock_ticks()
                guard now >= clock.ticks else { return .error(5) }
                if wall {
                    guard let value = Self.wall.at(now) else { return .error(5) }
                    seconds = value.seconds
                    if id != 13 { fraction = timeval ? value.nanos / 1000 : value.nanos }
                } else {
                    let ticks = now - clock.ticks
                    seconds = ticks / hz
                    fraction = (ticks % hz) * 1_000_000_000 / hz
                }
            }
            guard UserSpace.write(out, 16, { bytes in
                for i in 0..<8 {
                    bytes[i] = UInt8(truncatingIfNeeded: seconds >> (8 * i))
                    bytes[i + 8] = UInt8(truncatingIfNeeded: fraction >> (8 * i))
                }
            }) else { return .error(14) }
        }
        if timeval, r.x1 != 0, !store(r.x1, 0) { return .error(14) }
        return .value(0)
    }

    // FreeBSD kern_time.c: only interrupted relative sleeps copy out a
    // remainder. A signal delivered after expiry does not turn success into
    // EINTR. The clock_nanosleep ABI returns its errno as a normal value.
    static func interruptedSleep(_ r: UserFrame, deadline: UInt64) -> ResultCode {
        let now = clock_ticks()
        guard deadline > now else { return .value(0) }
        let posix = r.x8 == 244
        let out = posix ? r.x3 : r.x1
        var error: UInt64 = 4
        if out != 0 && (!posix || r.x1 & 0xffff_ffff == 0) {
            // sleepError checked the counter frequency before arming.
            let ticks = deadline - now
            let seconds = ticks / frequency
            let nanos = (ticks % frequency) * 1_000_000_000 / frequency
            if !UserSpace.write(out, 16, { bytes in
                for i in 0..<8 {
                    bytes[i] = UInt8(truncatingIfNeeded: seconds >> (8 * i))
                    bytes[i + 8] = UInt8(truncatingIfNeeded: nanos >> (8 * i))
                }
            }) { error = 14 }
        }
        return posix ? .value(error) : .error(error)
    }

    // Convert relative durations or absolute times to a hardware deadline.
    // Round up to a whole tick so a short interval cannot end prematurely.
    static func wallSleep(_ r: UserFrame) -> Bool {
        guard r.x8 == 244, r.x1 & 0xffff_ffff == 1 else { return false }
        switch r.x0 & 0xffff_ffff {
        case 0, 9, 10, 13: return true
        default: return false
        }
    }

    static func sleepError(_ r: UserFrame, wait: (UInt64) -> UInt64 = clock_wait) -> UInt64 {
        let posix = r.x8 == 244
        let request = posix ? r.x2 : r.x0
        guard let (seconds, nanos) = UserSpace.read(request, 16, {
            ($0.littleWord(at: 0), $0.littleWord(at: 8))
        }) else { return 14 }
        let flags = posix ? r.x1 & 0xffff_ffff : 0
        guard nanos < 1_000_000_000, flags <= 1 else { return 22 }
        let wall: Bool
        switch posix ? r.x0 & 0xffff_ffff : 0 {
        case 0, 9, 10, 13: wall = true
        case 4, 5, 7, 8, 11, 12: wall = false
        case 1, 2, 15, 16: return 45
        default: return 22
        }
        if seconds > Int64.max || (seconds == 0 && nanos == 0) { return 0 }
        let hz = clock.frequency
        guard hz >= 1000, hz <= 16_000_000_000 else { return 5 }
        let now = clock_ticks()
        if flags == 1 && wall {
            guard Self.wall.base != nil else { return 5 }
            guard let deadline = realtimeDeadline(seconds, nanos) else { return 22 }
            if deadline <= clock_ticks() { return 0 }
            return wait(deadline) == 0 ? 45 : 0
        }
        let base = flags == 1 ? clock.ticks : now
        let fraction = (nanos * hz + 999_999_999) / 1_000_000_000
        guard fraction <= UInt64.max - base,
              seconds <= (UInt64.max - base - fraction) / hz else { return 22 }
        let deadline = base + seconds * hz + fraction
        if deadline <= now { return 0 }
        return wait(deadline) == 0 ? 45 : 0
    }

    // Pack each supported MIB component into 16 bits, most significant
    // component first. OID_AUTO identifiers are local to this kernel.
    private enum Key: UInt64 {
        case ostype = 0x10001, release = 0x10002, version = 0x10004, hostname = 0x1000a
        case boottime = 0x10015, osreldate = 0x10018, ident = 0x10400, build = 0x10401
        case maxProc = 0x10006, maxFiles = 0x10007, argMax = 0x10008, groups = 0x10012
        case maxFD = 0x1001b, maxUserProc = 0x1001c, byteOrder = 0x60004
        case random = 0x10025, pidMax = 0x10402, devname = 0x10403, console = 0x10404, secureLevel = 0x10009
        case guest = 0x1040a
        case ccpu = 0x1040b, fscale, cpuTime, cpuTimes, lastPID
        case clockrate = 0x1000c, loadavg = 0x20002, bufspace = 0x30402
        case swapMax = 0x20404, dmmax
        case active = 0x0002_0406_0400_0400, inactive, wired, free, total, laundry
        case swapPagesIn = 0x0002_0406_0400_0406, swapPagesOut
        case maxUserWired = 0x20403
        case swapTotal = 0x20400, swapCount = 0x20401, swapInfo = 0x20402, firstSwap = 0x204020000
        case inotifyEvents = 0x0003_0401_0400
        case availPages = 0x60400, rootMountHold = 0x30400, localBase = 0x80015
        case mac = 0x0400_0401, macVersion = 0x0400_0401_0400, macLabeled = 0x0400_0401_0401
        #if MAC_BIBA
        case biba = 0x0400_0401_0403, bibaEnabled = 0x0400_0401_0403_0400
        #endif
        case ifoff = 0x0400_0401_0402
        case ifoffEnabled = 0x0400_0401_0402_0400, ifoffLoop = 0x0400_0401_0402_0401
        case ifoffOther = 0x0400_0401_0402_0402, ifoffBPF = 0x0400_0401_0402_0403
        case exterrStrings = 0x0001_0405_0402
        case capMode = 0x0001_0405_0403, capRights = 0x0001_0405_0404
        case msgmni = 0x0001_001e_0400, msgmnb = 0x0001_001e_0401
        case msgtql = 0x0001_001e_0402, msgmax = 0x0001_001e_0403
        case msgssz = 0x0001_001e_0404, msgseg = 0x0001_001e_0405
        case cpuSetSize = 0x0001_0407_0400, cpuSetMinimum = 0x0001_0407_0401
        #if FFCLOCK
        case ffclock = 0x0001_0405_0401, ffclockVersion = 0x0001_0408_0400_0400
        #endif
        case racct = 0x0001_0406_0400
        case devctlQueue = 0x0006_0401_0400
        case localSendSpace = 0x0004_0001_0001_0400, localReceiveSpace
        #if NETWORK
        case inet = 0x0001_0405_0400
        case fibs = 0x0004_0400
        case currentFib = 0x0004_0401
        case tcpLog = 0x0004_0002_0006_0400
        case udpLog = 0x0004_0002_0011_0400
        case tcpExtensions = 0x0004_0002_0006_0401
        case tcpKeepalive = 0x0004_0002_0006_0402
        case dropSynFin = 0x0004_0002_0006_0403
        case broadcastEcho = 0x0004_0002_0001_0400
        case dropRedirect = 0x0004_0002_0001_0401
        case logRedirect = 0x0004_0002_0001_0402
        case forward = 0x0004_0002_0000_0001
        case sourceRoute = 0x0004_0002_0000_0008
        case acceptSource = 0x0004_0002_0000_000d
        case portFirst = 0x0004_0002_0000_0400, portLast
        case arpProxy = 0x0004_0012_0400_0400
        #endif
        case mapAtZero = 0x0400_0402_0400
        case jailed = 0x0400_0400_0400, jailVnet = 0x0400_0400_0401
        // libjail discovers parameter types via CTL_SYSCTL_NAME2OID
        // and CTL_SYSCTL_OIDFMT, then reads the size of string fields.
        case jailID = 0x0400_0400_0402_0001, jailName, jailPath, jailHostname
        case jailPersist, jailDying, jailParent, jailChildren, jailChildLimit
        case jailIPv4, jailIPv6
        case machine = 0x60001, ncpu = 0x60003, pagesize = 0x60007, arch = 0x6000b
        case physMem = 0x60005, realMem = 0x6000c
        case smpMaxID = 0x0001_0409_0400, smpMaxCPUs, smpActive, smpCPUs, smpThreads, smpCores

        var ifoffSetting: Bool {
            switch self {
            case .ifoffEnabled, .ifoffLoop, .ifoffOther, .ifoffBPF: true
            default: false
            }
        }

        // Root may request the current behavior during rc. A different
        // setting fails instead of reporting an unsupported live change.
        var fixedSetting: UInt64? {
            switch self {
            case .devctlQueue: 0
            #if NETWORK
            case .dropSynFin, .dropRedirect: 1
            case .tcpLog, .udpLog, .tcpExtensions, .tcpKeepalive, .broadcastEcho,
                 .logRedirect, .forward, .sourceRoute, .acceptSource, .arpProxy: 0
            #endif
            default: nil
            }
        }

        static func indexed(_ mib: Span<UInt8>) -> Key? {
            guard mib.count == 8 || mib.count == 12 || mib.count == 16 else { return nil }
            var id: UInt64 = 0
            for i in 0..<(mib.count / 4) {
                let p = i * 4
                guard mib[p + 2] == 0, mib[p + 3] == 0 else { return nil }
                id = (id << 16) | (UInt64(mib[p + 1]) << 8) | UInt64(mib[p])
                if id == 0 { return nil } // no leading CTL_SYSCTL in a leaf
            }
            return Key(rawValue: id)
        }

        func withName<T>(_ body: (String) -> T) -> T {
            switch self {
            case .console: body("kern.console")
            case .localSendSpace: body("net.local.stream.sendspace")
            case .localReceiveSpace: body("net.local.stream.recvspace")
            case .ccpu: body("kern.ccpu")
            case .fscale: body("kern.fscale")
            case .cpuTime: body("kern.cp_time")
            case .cpuTimes: body("kern.cp_times")
            case .lastPID: body("kern.lastpid")
            case .clockrate: body("kern.clockrate")
            case .loadavg: body("vm.loadavg")
            case .bufspace: body("vfs.bufspace")
            case .swapMax: body("vm.swap_maxpages")
            case .dmmax: body("vm.dmmax")
            case .active: body("vm.stats.vm.v_active_count")
            case .inactive: body("vm.stats.vm.v_inactive_count")
            case .wired: body("vm.stats.vm.v_wire_count")
            case .free: body("vm.stats.vm.v_free_count")
            case .total: body("vm.stats.vm.v_page_count")
            case .laundry: body("vm.stats.vm.v_laundry_count")
            case .swapPagesIn: body("vm.stats.vm.v_swappgsin")
            case .swapPagesOut: body("vm.stats.vm.v_swappgsout")
            case .guest: body("kern.vm_guest")
            #if MAC_BIBA
            case .biba: body("security.mac.biba")
            case .bibaEnabled: body("security.mac.biba.enabled")
            #endif
            case .ifoff: body("security.mac.ifoff")
            case .ifoffEnabled: body("security.mac.ifoff.enabled")
            case .ifoffLoop: body("security.mac.ifoff.lo_enabled")
            case .ifoffOther: body("security.mac.ifoff.other_enabled")
            case .ifoffBPF: body("security.mac.ifoff.bpfrecv_enabled")
            case .mac: body("security.mac")
            case .macVersion: body("security.mac.version")
            case .macLabeled: body("security.mac.labeled")
            case .random: body("kern.arandom")
            case .secureLevel: body("kern.securelevel")
            case .ostype: body("kern.ostype")
            case .release: body("kern.osrelease")
            case .version: body("kern.version")
            case .hostname: body("kern.hostname")
            case .boottime: body("kern.boottime")
            case .osreldate: body("kern.osreldate")
            case .ident: body("kern.ident")
            case .build: body("kern.build_id")
            #if FFCLOCK
            case .ffclock: body("kern.features.ffclock")
            case .ffclockVersion: body("kern.sysclock.ffclock.version")
            #endif
            case .racct: body("kern.racct.enable")
            case .devname: body("kern.devname")
            case .pidMax: body("kern.pid_max")
            case .machine: body("hw.machine")
            case .capMode: body("kern.features.security_capability_mode")
            case .capRights: body("kern.features.security_capabilities")
            case .exterrStrings: body("kern.features.exterr_strings")
            case .cpuSetSize: body("kern.sched.cpusetsize")
            case .cpuSetMinimum: body("kern.sched.cpusetsizemin")
            case .physMem: body("hw.physmem")
            case .realMem: body("hw.realmem")
            case .smpMaxID: body("kern.smp.maxid")
            case .smpMaxCPUs: body("kern.smp.maxcpus")
            case .smpActive: body("kern.smp.active")
            case .smpCPUs: body("kern.smp.cpus")
            case .smpThreads: body("kern.smp.threads_per_core")
            case .smpCores: body("kern.smp.cores")
            case .ncpu: body("hw.ncpu")
            case .maxUserWired: body("vm.max_user_wired")
            case .swapTotal: body("vm.swap_total")
            case .swapCount: body("vm.nswapdev")
            case .swapInfo: body("vm.swap_info")
            case .firstSwap: body("vm.swap_info.0")
            case .availPages: body("hw.availpages")
            case .devctlQueue: body("hw.bus.devctl_queue")
            #if NETWORK
            case .inet: body("kern.features.inet")
            case .fibs: body("net.fibs")
            case .currentFib: body("net.my_fibnum")
            case .tcpLog: body("net.inet.tcp.log_in_vain")
            case .udpLog: body("net.inet.udp.log_in_vain")
            case .tcpExtensions: body("net.inet.tcp.rfc1323")
            case .tcpKeepalive: body("net.inet.tcp.always_keepalive")
            case .dropSynFin: body("net.inet.tcp.drop_synfin")
            case .broadcastEcho: body("net.inet.icmp.bmcastecho")
            case .dropRedirect: body("net.inet.icmp.drop_redirect")
            case .logRedirect: body("net.inet.icmp.log_redirect")
            case .forward: body("net.inet.ip.forwarding")
            case .sourceRoute: body("net.inet.ip.sourceroute")
            case .acceptSource: body("net.inet.ip.accept_sourceroute")
            case .portFirst: body("net.inet.ip.portrange.first")
            case .portLast: body("net.inet.ip.portrange.last")
            case .arpProxy: body("net.link.ether.inet.proxyall")
            #endif
            case .mapAtZero: body("security.bsd.map_at_zero")
            case .jailed: body("security.jail.jailed")
            case .jailVnet: body("security.jail.vnet")
            case .jailID: body("security.jail.param.jid")
            case .jailName: body("security.jail.param.name")
            case .jailPath: body("security.jail.param.path")
            case .jailHostname: body("security.jail.param.host.hostname")
            case .jailPersist: body("security.jail.param.persist")
            case .jailDying: body("security.jail.param.dying")
            case .jailParent: body("security.jail.param.parent")
            case .jailChildren: body("security.jail.param.children.cur")
            case .jailChildLimit: body("security.jail.param.children.max")
            case .jailIPv4: body("security.jail.param.ip4.addr")
            case .jailIPv6: body("security.jail.param.ip6.addr")
            case .inotifyEvents: body("vfs.inotify.max_queued_events")
            case .rootMountHold: body("vfs.root_mount_hold")
            case .localBase: body("user.localbase")
            case .pagesize: body("hw.pagesize")
            case .arch: body("hw.machine_arch")
            case .maxProc: body("kern.maxproc")
            case .msgmni: body("kern.ipc.msgmni")
            case .msgmnb: body("kern.ipc.msgmnb")
            case .msgtql: body("kern.ipc.msgtql")
            case .msgmax: body("kern.ipc.msgmax")
            case .msgssz: body("kern.ipc.msgssz")
            case .msgseg: body("kern.ipc.msgseg")
            case .maxFiles: body("kern.maxfiles")
            case .argMax: body("kern.argmax")
            case .groups: body("kern.ngroups")
            case .maxFD: body("kern.maxfilesperproc")
            case .maxUserProc: body("kern.maxprocperuid")
            case .byteOrder: body("hw.byteorder")
            }
        }

        static func named(_ name: Span<UInt8>) -> Key? {
            if Key.localSendSpace.withName({ name.equals($0) }) { return .localSendSpace }
            if Key.localReceiveSpace.withName({ name.equals($0) }) { return .localReceiveSpace }
            #if NETWORK
            if Key.fibs.withName({ name.equals($0) }) { return .fibs }
            if Key.currentFib.withName({ name.equals($0) }) { return .currentFib }
            if Key.tcpLog.withName({ name.equals($0) }) { return .tcpLog }
            if Key.udpLog.withName({ name.equals($0) }) { return .udpLog }
            if Key.tcpExtensions.withName({ name.equals($0) }) { return .tcpExtensions }
            if Key.tcpKeepalive.withName({ name.equals($0) }) { return .tcpKeepalive }
            if Key.dropSynFin.withName({ name.equals($0) }) { return .dropSynFin }
            if Key.broadcastEcho.withName({ name.equals($0) }) { return .broadcastEcho }
            if Key.dropRedirect.withName({ name.equals($0) }) { return .dropRedirect }
            if Key.logRedirect.withName({ name.equals($0) }) { return .logRedirect }
            if Key.forward.withName({ name.equals($0) }) { return .forward }
            if Key.sourceRoute.withName({ name.equals($0) }) { return .sourceRoute }
            if Key.acceptSource.withName({ name.equals($0) }) { return .acceptSource }
            if Key.portFirst.withName({ name.equals($0) }) { return .portFirst }
            if Key.portLast.withName({ name.equals($0) }) { return .portLast }
            if Key.arpProxy.withName({ name.equals($0) }) { return .arpProxy }
            if Key.inet.withName({ name.equals($0) }) { return .inet }
            #endif
            if Key.devctlQueue.withName({ name.equals($0) }) { return .devctlQueue }
            if Key.mapAtZero.withName({ name.equals($0) }) { return .mapAtZero }
            if Key.jailed.withName({ name.equals($0) }) { return .jailed }
            if Key.jailVnet.withName({ name.equals($0) }) { return .jailVnet }
            if name.count > 20 && name.extracting(0..<20).equals("security.jail.param.") {
                for id in Key.jailID.rawValue...Key.jailIPv6.rawValue {
                    if let key = Key(rawValue: id), key.withName({ name.equals($0) }) { return key }
                }
            }
            if Key.inotifyEvents.withName({ name.equals($0) }) { return .inotifyEvents }
            if Key.rootMountHold.withName({ name.equals($0) }) { return .rootMountHold }
            if Key.localBase.withName({ name.equals($0) }) { return .localBase }
            if name.equals("vm.max_user_wired") { return .maxUserWired }
            if Key.ccpu.withName({ name.equals($0) }) { return .ccpu }
            if Key.fscale.withName({ name.equals($0) }) { return .fscale }
            if Key.cpuTime.withName({ name.equals($0) }) { return .cpuTime }
            if Key.cpuTimes.withName({ name.equals($0) }) { return .cpuTimes }
            if Key.lastPID.withName({ name.equals($0) }) { return .lastPID }
            if Key.clockrate.withName({ name.equals($0) }) { return .clockrate }
            if Key.loadavg.withName({ name.equals($0) }) { return .loadavg }
            if Key.bufspace.withName({ name.equals($0) }) { return .bufspace }
            if Key.swapMax.withName({ name.equals($0) }) { return .swapMax }
            if Key.dmmax.withName({ name.equals($0) }) { return .dmmax }
            if Key.active.withName({ name.equals($0) }) { return .active }
            if Key.inactive.withName({ name.equals($0) }) { return .inactive }
            if Key.wired.withName({ name.equals($0) }) { return .wired }
            if Key.free.withName({ name.equals($0) }) { return .free }
            if Key.total.withName({ name.equals($0) }) { return .total }
            if Key.laundry.withName({ name.equals($0) }) { return .laundry }
            if Key.swapPagesIn.withName({ name.equals($0) }) { return .swapPagesIn }
            if Key.swapPagesOut.withName({ name.equals($0) }) { return .swapPagesOut }
            if name.equals("vm.swap_total") { return .swapTotal }
            if name.equals("vm.nswapdev") { return .swapCount }
            if name.equals("vm.swap_info") { return .swapInfo }
            if name.equals("vm.swap_info.0") { return .firstSwap }
            if name.equals("hw.availpages") { return .availPages }
            #if MAC_BIBA
            if name.equals("security.mac.biba") { return .biba }
            if name.equals("security.mac.biba.enabled") { return .bibaEnabled }
            #endif
            if name.equals("security.mac.ifoff") { return .ifoff }
            if name.equals("security.mac.ifoff.enabled") { return .ifoffEnabled }
            if name.equals("security.mac.ifoff.lo_enabled") { return .ifoffLoop }
            if name.equals("security.mac.ifoff.other_enabled") { return .ifoffOther }
            if name.equals("security.mac.ifoff.bpfrecv_enabled") { return .ifoffBPF }
            if name.equals("security.mac") { return .mac }
            if name.equals("security.mac.version") { return .macVersion }
            if name.equals("security.mac.labeled") { return .macLabeled }
            if name.equals("kern.arandom") { return .random }
            if name.equals("kern.console") { return .console }
            if name.equals("kern.vm_guest") { return .guest }
            if name.equals("kern.securelevel") { return .secureLevel }
            if Key.ostype.withName({ name.equals($0) }) { return .ostype }
            if Key.release.withName({ name.equals($0) }) { return .release }
            if Key.version.withName({ name.equals($0) }) { return .version }
            if Key.hostname.withName({ name.equals($0) }) { return .hostname }
            if Key.boottime.withName({ name.equals($0) }) { return .boottime }
            if Key.osreldate.withName({ name.equals($0) }) { return .osreldate }
            if Key.ident.withName({ name.equals($0) }) { return .ident }
            if Key.build.withName({ name.equals($0) }) { return .build }
            #if FFCLOCK
            if Key.ffclock.withName({ name.equals($0) }) { return .ffclock }
            if Key.ffclockVersion.withName({ name.equals($0) }) { return .ffclockVersion }
            #endif
            if Key.racct.withName({ name.equals($0) }) { return .racct }
            if Key.devname.withName({ name.equals($0) }) { return .devname }
            if Key.pidMax.withName({ name.equals($0) }) { return .pidMax }
            if Key.machine.withName({ name.equals($0) }) { return .machine }
            if Key.capMode.withName({ name.equals($0) }) { return .capMode }
            if Key.capRights.withName({ name.equals($0) }) { return .capRights }
            if Key.exterrStrings.withName({ name.equals($0) }) { return .exterrStrings }
            if Key.cpuSetSize.withName({ name.equals($0) }) { return .cpuSetSize }
            if Key.cpuSetMinimum.withName({ name.equals($0) }) { return .cpuSetMinimum }
            if Key.physMem.withName({ name.equals($0) }) { return .physMem }
            if Key.realMem.withName({ name.equals($0) }) { return .realMem }
            if Key.smpMaxID.withName({ name.equals($0) }) { return .smpMaxID }
            if Key.smpMaxCPUs.withName({ name.equals($0) }) { return .smpMaxCPUs }
            if Key.smpActive.withName({ name.equals($0) }) { return .smpActive }
            if Key.smpCPUs.withName({ name.equals($0) }) { return .smpCPUs }
            if Key.smpThreads.withName({ name.equals($0) }) { return .smpThreads }
            if Key.smpCores.withName({ name.equals($0) }) { return .smpCores }
            if Key.ncpu.withName({ name.equals($0) }) { return .ncpu }
            if Key.pagesize.withName({ name.equals($0) }) { return .pagesize }
            if Key.arch.withName({ name.equals($0) }) { return .arch }
            if name.equals("kern.ipc.msgmni") { return .msgmni }
            if name.equals("kern.ipc.msgmnb") { return .msgmnb }
            if name.equals("kern.ipc.msgtql") { return .msgtql }
            if name.equals("kern.ipc.msgmax") { return .msgmax }
            if name.equals("kern.ipc.msgssz") { return .msgssz }
            if name.equals("kern.ipc.msgseg") { return .msgseg }
            if Key.maxProc.withName({ name.equals($0) }) { return .maxProc }
            if Key.maxFiles.withName({ name.equals($0) }) { return .maxFiles }
            if Key.argMax.withName({ name.equals($0) }) { return .argMax }
            if Key.groups.withName({ name.equals($0) }) { return .groups }
            if Key.maxFD.withName({ name.equals($0) }) { return .maxFD }
            if Key.maxUserProc.withName({ name.equals($0) }) { return .maxUserProc }
            if Key.byteOrder.withName({ name.equals($0) }) { return .byteOrder }
            return nil
        }

        func withFormat<T>(_ body: (UInt8, String) -> T) -> T {
            switch self {
            #if MAC_BIBA
            case .biba: body(1, "N")
            case .bibaEnabled: body(2, "I")
            #endif
            case .mac, .ifoff, .swapInfo: body(1, "N")
            case .firstSwap: body(5, "S,xswdev")
            case .cpuTime, .cpuTimes: body(7, "LU")
            case .ccpu, .total: body(6, "IU")
            case .active, .inactive, .laundry, .wired, .free: body(15, "IU")
            case .swapPagesIn, .swapPagesOut: body(9, "QU")
            case .bufspace: body(7, "L")
            case .swapMax: body(8, "LU")
            case .clockrate: body(5, "S,clockinfo")
            case .loadavg: body(5, "S,loadavg")
            case .swapCount, .dmmax, .lastPID, .fscale: body(2, "I")
            case .ifoffEnabled, .ifoffLoop, .ifoffOther, .ifoffBPF: body(2, "I")
            case .cpuSetMinimum, .macVersion: body(6, "IU")
            case .macLabeled, .swapTotal: body(9, "QU")
            case .availPages: body(7, "L")
            case .physMem, .realMem, .maxUserWired, .localSendSpace, .localReceiveSpace: body(8, "LU")
            case .random: body(5, "")
            case .boottime: body(5, "S,timeval")
            case .jailID, .jailParent, .jailChildren, .jailChildLimit: body(2, "I")
            case .jailPersist, .jailDying: body(2, "B")
            case .jailIPv4: body(5, "S,in_addr,a")
            case .jailIPv6: body(5, "S,in6_addr,a")
            #if NETWORK
            case .inet, .fibs, .currentFib, .tcpLog, .udpLog, .tcpExtensions, .tcpKeepalive,
                 .dropSynFin, .broadcastEcho, .dropRedirect, .logRedirect, .forward,
                 .sourceRoute, .acceptSource, .portFirst, .portLast, .arpProxy: body(2, "I")
            #endif
            #if FFCLOCK
            case .ffclock, .ffclockVersion: body(2, "I")
            #endif
            case .capMode, .capRights, .exterrStrings, .cpuSetSize, .racct, .devctlQueue, .jailed, .jailVnet, .secureLevel, .ncpu, .pagesize,
                 .smpMaxID, .smpMaxCPUs, .smpActive, .smpCPUs, .smpThreads, .smpCores,
                 .mapAtZero, .pidMax, .osreldate, .maxProc, .maxFiles,
                 .msgmni, .msgmnb, .msgtql, .msgmax, .msgssz, .msgseg,
                 .inotifyEvents, .argMax, .groups, .maxFD, .maxUserProc, .byteOrder: body(2, "I")
            default: body(3, "A")
            }
        }
    }

    static func sysctl(_ r: UserFrame, uid: UInt64, jailHost: Span<UInt8> = .init()) -> ResultCode {
        #if NETWORK && INTERFACES
        if let answer = Interfaces.sysctl(r) { return answer }
        #endif
        var key: Key?
        var translate = false
        var query: UInt64 = 0
        if r.x8 == 202 {
            let count = r.x1 & 0xffff_ffff
            guard count >= 2, count <= 24 else { return .error(22) }
            guard let result = UserSpace.read(r.x0, count * 4, { mib -> Key? in
                let prefix = mib.littleWord(at: 0)
                if prefix == 1 << 32 || prefix == 4 << 32 {
                    query = prefix >> 32 // CTL_SYSCTL_NAME or CTL_SYSCTL_OIDFMT
                    return Key.indexed(mib.extracting(8..<mib.count))
                }
                translate = count == 2 && prefix == 3 << 32 // CTL_SYSCTL_NAME2OID
                return Key.indexed(mib)
            }) else { return .error(14) }
            key = result
        }
        if r.x8 == 570 || translate {
            let name = translate ? r.x4 : r.x0
            let length = translate ? r.x5 : r.x1
            if !translate && (length == 0 || length > 1024) { return .error(22) }
            guard length > 0 else { return .error(2) }
            guard length < 1024 else { return .error(63) }
            guard let result = UserSpace.read(name, length, { Key.named($0) })
            else { return .error(14) }
            key = result
        }
        guard let key else { return .error(2) }
        if (key == .ifoff || key.ifoffSetting) && MACInterface.active == nil { return .error(2) }
        if !translate && r.x4 != 0 {
            guard query == 0 else { return .error(1) }
            if key.ifoffSetting || key == .maxUserWired {
                guard uid == 0 else { return .error(1) }
            } else if key != .devname { // devname takes a device number as input
                guard uid == 0, let expected = key.fixedSetting else { return .error(1) }
                guard r.x5 == 4 else { return .error(22) }
                guard let matches = UserSpace.read(r.x4, 4, {
                    $0[0] == UInt8(expected) && $0[1] == 0 && $0[2] == 0 && $0[3] == 0
                }) else { return .error(14) }
                guard matches else { return .error(22) }
            }
        }

        // Honor size queries and return a partial result with ENOMEM when
        // the caller's output buffer is short. No user pointers escape.
        let space: UInt64
        if r.x3 != 0 {
            guard let size = UserSpace.read(r.x3, 8, { $0.littleWord(at: 0) })
            else { return .error(14) }
            space = size
        } else { space = 0 }
        func reply(_ length: UInt64, _ fill: (inout MutableSpan<UInt8>) -> Void) -> ResultCode {
            let n = r.x2 == 0 ? length : min(length, space)
            if r.x2 != 0, n > 0, !UserSpace.write(r.x2, n, fill) { return .error(14) }
            if r.x3 != 0, !store(r.x3, n) { return .error(14) }
            return n == length ? .value(0) : .error(12)
        }
        func number(_ value: UInt64, _ length: UInt64 = 4) -> ResultCode {
            reply(length) { bytes in
                for i in 0..<bytes.count { bytes[i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
            }
        }
        func string(_ text: String) -> ResultCode {
            let value = text.utf8Span.span
            return reply(UInt64(value.count + 1)) { bytes in
                for i in 0..<bytes.count { bytes[i] = i == value.count ? 0 : value[i] }
            }
        }
        if translate {
            let depth = key.rawValue >> 48 != 0 ? 4 : key.rawValue > UInt32.max ? 3 : 2
            return reply(UInt64(depth * 4)) { bytes in
                for i in 0..<bytes.count {
                    let component = (key.rawValue >> (16 * (depth - 1 - i / 4))) & 0xffff
                    bytes[i] = UInt8(truncatingIfNeeded: component >> (8 * (i % 4)))
                }
            }
        }
        if query == 1 { return key.withName(string) }
        if query == 4 {
            return key.withFormat { kind, format in
                let name = format.utf8Span.span
                return reply(UInt64(5 + name.count)) { bytes in
                    bytes.update(repeating: 0)
                    if !bytes.isEmpty { bytes[0] = kind }
                    if bytes.count >= 4 {
                        switch key {
                        case .jailID, .jailPath: bytes[2] = 8; bytes[3] = 0x80 // CTLFLAG_RDTUN
                        case .maxUserWired, .jailName, .jailHostname, .jailPersist, .jailChildLimit, .jailIPv4, .jailIPv6:
                            bytes[3] = 0xc0
                        default: bytes[3] = key.fixedSetting != nil || key.ifoffSetting ? 0xc0 : 0x80
                        }
                    }
                    for i in 0..<name.count where i + 4 < bytes.count { bytes[i + 4] = name[i] }
                }
            }
        }
        switch key {
        case .mac, .ifoff: return .error(21) // nodes used by libc mac_is_present
        case .ifoffEnabled, .ifoffLoop, .ifoffOther, .ifoffBPF:
            guard var policy = MACInterface.active else { return .error(2) }
            func exchange(_ value: inout UInt32) -> ResultCode {
                let reply = number(UInt64(value))
                guard case .value = reply, r.x4 != 0 else { return reply }
                guard r.x5 == 4 else { return .error(22) }
                guard let next = UserSpace.read(r.x4, 4, { bytes in
                    var n: UInt32 = 0
                    for i in 0..<4 { n |= UInt32(bytes[i]) << (8 * i) }
                    return n
                }) else { return .error(14) }
                value = next
                return reply
            }
            let result: ResultCode
            switch key {
            case .ifoffEnabled: result = exchange(&policy.enabled)
            case .ifoffLoop: result = exchange(&policy.loopback)
            case .ifoffOther: result = exchange(&policy.other)
            default: result = exchange(&policy.bpf)
            }
            if r.x4 != 0, case .value = result { MACInterface.active = policy }
            return result
        case .maxUserWired:
            let old = number(UserSpace.maxUserWired, 8)
            guard case .value = old, r.x4 != 0 else { return old }
            guard r.x5 == 8 else { return .error(22) }
            guard let next = UserSpace.read(r.x4, 8, { $0.littleWord(at: 0) }) else { return .error(14) }
            UserSpace.maxUserWired = next
            return old
        case .ccpu: return number(0) // FreeBSD ULE, see sched_shim.c
        case .fscale: return number(CPUAccounting.scale)
        case .lastPID: return number(unsafe accounting.lastPID)
        case .clockrate:
            return reply(20) { bytes in
                for i in 0..<bytes.count {
                    let v: UInt64
                    switch i / 4 {
                    case 0: v = 100
                    case 1: v = 10000
                    case 2: v = 0
                    default: v = CPUAccounting.statHz
                    }
                    bytes[i] = UInt8(truncatingIfNeeded: v >> (8 * (i % 4)))
                }
            }
        case .cpuTime, .cpuTimes:
            #if hasFeature(Embedded)
            let cpus = Int(SMP.userCount)
            #else
            let cpus = 1
            #endif
            let sums = unsafe accounting.counters(now: monotonicTicks, frequency: frequency,
                                                   cpus: cpus, aggregate: key == .cpuTime)
            return reply(key == .cpuTime ? 40 : UInt64(40 * cpus)) { bytes in
                for i in 0..<bytes.count {
                    bytes[i] = UInt8(truncatingIfNeeded: sums[i / 8] >> (8 * (i % 8)))
                }
            }
        case .loadavg:
            let load = unsafe accounting.load
            return reply(24) { bytes in
                for i in 0..<bytes.count {
                    let v = i < 12 ? load[i / 4] : i >= 16 && i < 20 ? CPUAccounting.scale : 0
                    bytes[i] = UInt8(truncatingIfNeeded: v >> (8 * (i % 4)))
                }
            }
        case .dmmax: return number(UInt64(SwapDevice.blocks - SwapDevice.usable))
        case .swapMax: return number(UInt64(SwapDevice.usable), 8)
        case .bufspace: return number(TopMemory.bufferBytes, 8)
        case .swapPagesIn: return number(TopMemory.swapPagesIn, 8)
        case .swapPagesOut: return number(TopMemory.swapPagesOut, 8)
        case .active: return number(UInt64(TopMemory.active))
        case .inactive: return number(UInt64(TopMemory.inactive))
        case .laundry: return number(UInt64(TopMemory.laundry))
        case .wired: return number(UInt64(TopMemory.wired))
        case .free: return number(UInt64(TopMemory.free))
        case .total: return number(UInt64(TopMemory.total))
        case .swapTotal: return number(SwapDevice.active ? UInt64(SwapDevice.blocks) * 4096 : 0, 8)
        case .swapCount: return number(SwapDevice.active ? 1 : 0)
        case .swapInfo: return .error(22) // the handler requires an index
        case .firstSwap:
            guard SwapDevice.active else { return .error(2) }
            // FreeBSD LP64 struct xswdev, version 2. Device zero in the
            // list is md1. Report actual occupied slots, excluding labels.
            let words: InlineArray<4, UInt64> = [
                2, SwapDevice.id, UInt64(SwapDevice.blocks) << 32, UInt64(SwapDevice.used)
            ]
            return reply(32) { data in
                for i in 0..<data.count {
                    data[i] = UInt8(truncatingIfNeeded: words[i / 8] >> ((i % 8) * 8))
                }
            }
        case .macVersion: return number(6)
        #if MAC_BIBA
        case .biba: return .error(21)
        case .bibaEnabled: return number(1)
        case .macLabeled: return number(5, 8) // MPC_OBJECT_CRED | MPC_OBJECT_VNODE
        #else
        case .macLabeled: return number(0, 8)
        #endif
        case .random: // KERN_ARND
            var complete = true
            let result = reply(min(space, 256)) { complete = random(&$0) }
            return complete ? result : .error(5)
        case .console: return string("ttyu0,/ttyu0,")
        case .guest:
            if Platform.virtual { return string("generic") }
            return string("none")
        #if FFCLOCK
        case .ffclock: return number(1)
        case .ffclockVersion: return number(2)
        #endif
        case .racct:
            #if RACCT
            return number(1)
            #else
            return number(0)
            #endif
        case .mapAtZero: return number(0) // User mappings always exclude page zero.
        case .jailed: return number(jailHost.isEmpty ? 0 : 1)
        case .jailName, .jailHostname: return string("256")
        case .jailPath: return string("1024")
        case .jailIPv4: return number(4, 8)
        case .jailIPv6: return number(16, 8)
        case .jailID, .jailParent, .jailChildren, .jailChildLimit, .jailPersist, .jailDying:
            return number(0)
        case .devctlQueue, .jailVnet: return number(0)
        #if NETWORK
        case .inet, .fibs: return number(1)
        case .currentFib: return number(0)
        case .portFirst: return number(10000)
        case .portLast: return number(65535)
        case .tcpLog, .udpLog, .tcpExtensions, .tcpKeepalive, .broadcastEcho, .dropSynFin,
             .dropRedirect, .logRedirect, .forward, .sourceRoute, .acceptSource, .arpProxy:
            return number(key.fixedSetting ?? 0)
        #endif
        case .inotifyEvents: return number(UInt64(DescriptorCapacity.events))
        case .localSendSpace, .localReceiveSpace: return number(DescriptorCapacity.socketBuffer, 8)
        case .rootMountHold: return string("")
        case .localBase: return string("/usr/local")
        case .secureLevel: return number(0xffff_ffff) // -1, securelevels disabled
        case .maxFD: return number(UInt64(DescriptorCapacity.perProcess))
        case .maxProc, .maxUserProc: return number(UserSpace.pidMax)
        case .maxFiles: return number(UInt64(DescriptorCapacity.system))
        case .msgmni: return number(MessageCapacity.queues)
        case .msgmnb: return number(MessageCapacity.perQueue)
        case .msgtql: return number(MessageCapacity.messages)
        case .msgmax: return number(MessageCapacity.bytes)
        case .msgssz: return number(8)
        case .msgseg: return number(MessageCapacity.bytes / 8)
        // _SC_PHYS_PAGES is the total number of managed frames across
        // processes, independent of current use and reserved boot memory.
        // FreeBSD physmem is the managed page count, independent of how
        // many pages are free. Firmware RAM also covers reserved arenas.
        case .availPages: return number(UInt64(FrameAllocator.capacity), 8)
        case .physMem: return number(UInt64(FrameAllocator.capacity) * 4096, 8)
        case .realMem: return number(Platform.firmwareMemory & ~4095, 8)
        case .argMax: return number(15616)
        case .groups: return number(64)
        case .byteOrder: return number(1234)
        case .ostype: return string("FreeBSD")
        case .release: return string("15.2-RELEASE")
        case .version: return string("FreeBSD 15.2-RELEASE (SwiftBSD)")
        case .hostname:
            if jailHost.isEmpty { return string("swiftbsd") }
            return reply(UInt64(jailHost.count)) { bytes in
                for i in 0..<bytes.count { bytes[i] = jailHost[i] }
            }
        case .ident: return string("SwiftBSD")
        case .build: return string("SwiftBSD-15.2")
        case .devname:
            guard r.x5 == 8 else { return .error(22) }
            guard let device = UserSpace.read(r.x4, 8, { $0.littleWord(at: 0) }) else { return .error(14) }
            if device == SwapDevice.id { return string("md1") }
            guard device == 34 else { return .error(2) }
            return string("ttyu0")
        case .pidMax: return number(UserSpace.pidMax)
        case .osreldate: return number(1502000)
        case .boottime:
            guard let origin else { return .error(5) }
            return reply(16) { bytes in
                for i in 0..<bytes.count {
                    let word = i < 8 ? origin.seconds : origin.nanos / 1000
                    bytes[i] = UInt8(truncatingIfNeeded: word >> ((i % 8) * 8))
                }
            }
        // FreeBSD 15.2 GENERIC uses a 1024-bit cpuset_t. CPU 0 fits
        // in a one-byte mask, the size libthr requests for affinity.
        // feature_present(3) reports the compiled mode and rights APIs.
        case .capMode, .capRights: return number(1)
        case .exterrStrings: return number(1) // ExtendedError stores the format alongside its arguments.
        case .cpuSetSize: return number(128)
        case .cpuSetMinimum, .smpThreads: return number(1)
        case .smpMaxCPUs: return number(4) // compiled worker slots including the boot CPU
        case .ncpu, .smpCPUs, .smpCores, .smpMaxID, .smpActive:
            #if hasFeature(Embedded)
            let count = SMP.userCount
            #else
            let count: UInt64 = 1
            #endif
            if key == .smpMaxID { return number(count - 1) }
            if key == .smpActive { return number(count > 1 ? 1 : 0) }
            return number(count)
        case .pagesize: return number(4096)
        #if arch(x86_64)
        case .machine, .arch: return string("amd64")
        #else
        case .machine: return string("arm64")
        case .arch: return string("aarch64")
        #endif
        }
    }

    static func call(_ r: UserFrame, uid: UInt64 = 0) -> ResultCode? {
        switch r.x8 {
        case 116, 232, 234: return time(r)
        case 122, 233: return setTime(r, uid: uid)
        case 140: return adjust(r, uid: uid)
        case 176, 248: return networkTime(r, uid: uid)
        case 202, 570: return sysctl(r, uid: uid)
        case 240, 244:
            let error = sleepError(r)
            // clock_nanosleep returns its POSIX error as a normal result.
            return error == 0 || r.x8 == 244 ? .value(error) : .error(error)
        default: return nil
        }
    }
}

// FreeBSD 15.2 sys/timex.h, LP64. Only a privileged guest can declare
// synchronization. Until then the kernel reports STA_UNSYNC and TIME_ERROR.
extension SystemInfo {
    struct NTP: Sendable {
        var status: UInt64 = 0x40
        var rate: Int64 = 0
        var maximum: Int64 = 500_000
        var estimated: UInt64 = 500_000
        var updated: UInt64 = 0
        var tai: UInt64 = 0

        var state: UInt64 { status & 0x40 == 0 ? 0 : 5 }

        func maxError(_ uptime: UInt64) -> UInt64 {
            // FreeBSD increments time_maxerror by MAXFREQ / 1000 per
            // second. Uptime is bounded by UInt64.max / 1000 ticks.
            let drift = Int64((uptime - min(uptime, updated)) * 500)
            let (value, overflow) = maximum.addingReportingOverflow(drift)
            return UInt64(bitPattern: overflow ? .max : value)
        }
    }

    private static func networkTime(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let query = r.x8 == 248
        var value = wall
        var modes: UInt64 = 0
        var ntp = value.ntp
        if !query {
            guard let error = UserSpace.read(r.x0, 136, { bytes -> UInt64 in
                modes = bytes.littleWord(at: 0) & 0xffff_ffff
                if modes != 0 && uid != 0 { return 1 }
                // No PLL/FLL phase discipline, alternate clock or PPS source.
                // Reject the entire request before publishing any changes.
                guard modes & ~0x309e == 0 else { return 45 }
                if modes & 0x10 != 0 { // MOD_STATUS, preserve read-only bits
                    let bits = bytes.littleWord(at: 40) & 0xffff_00ff
                    guard bits & ~0x40 == 0 else { return 45 }
                    ntp.status = ntp.status & 0xff00 | bits
                }
                if modes & 0x2000 != 0 { ntp.status |= 0x2000 } // MOD_NANO
                if modes & 0x1000 != 0 { ntp.status &= ~0x2000 } // MOD_MICRO
                if modes & 2 != 0 { // MOD_FREQUENCY, clamp at +/-500 ppm
                    let rate = Int64(bitPattern: bytes.littleWord(at: 16))
                    ntp.rate = min(32_768_000, max(-32_768_000, rate))
                }
                if modes & 4 != 0 { ntp.maximum = Int64(bitPattern: bytes.littleWord(at: 24)) }
                if modes & 8 != 0 { ntp.estimated = bytes.littleWord(at: 32) }
                if modes & 0x80 != 0 { // MOD_TAI uses timex.constant
                    let tai = bytes.littleWord(at: 48)
                    if tai > 0 && tai <= Int64.max { ntp.tai = tai }
                }
                return 0
            }) else { return .error(14) }
            if error != 0 { return .error(error) }
        }
        let now = clock_ticks()
        guard let stamp = value.at(now) else { return .error(5) }
        let uptime = (now - clock.ticks) / frequency
        if modes != 0 {
            if modes & 4 != 0 { ntp.updated = uptime }
            if value.ntp.rate != ntp.rate {
                // Preserve both the current wall instant and queued adjtime.
                value.correction -= value.applied(now)
                value.rebase(at: now, to: stamp)
            }
            value.ntp = ntp
            wall = value
        }
        let ok = UserSpace.write(r.x0, query ? 48 : 136) { bytes in
            bytes.update(repeating: 0)
            func put(_ offset: Int, _ word: UInt64) {
                for i in 0..<8 { bytes[offset + i] = UInt8(truncatingIfNeeded: word >> (8 * i)) }
            }
            if query {
                put(0, stamp.seconds)
                put(8, stamp.nanos)
                put(16, ntp.maxError(uptime))
                put(24, ntp.estimated)
                put(32, ntp.tai)
                put(40, ntp.state)
            } else {
                put(0, modes)
                put(16, UInt64(bitPattern: ntp.rate))
                put(24, ntp.maxError(uptime))
                put(32, ntp.estimated)
                put(40, ntp.status)
                let resolution = (1_000_000_000 + frequency - 1) / frequency
                put(56, ntp.status & 0x2000 != 0 ? resolution : resolution / 1000)
                put(64, 500_000 * (65536 / 1000)) // MAXFREQ * SCALE_PPM
            }
        }
        return ok ? .value(ntp.state) : .error(14)
    }
}
