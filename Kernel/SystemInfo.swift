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
    static var monotonicEpochTicks: UInt64 { clock.ticks }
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

    // Keep keys in numeric MIB order for binary lookup and successor
    // walks. OID_AUTO numbers are private to this kernel. Three hex
    // digits per component fit five levels in a word. Components on
    // the wire are always full FreeBSD ints.
    private enum Key: Int {
        case nodeKern
        case ostype
        case release
        case osRevision
        case version
        case maxProc
        case maxFiles
        case argMax
        case secureLevel
        case hostname
        case hostID
        case clockrate
        case nodeProc
        case procAll
        case procPid
        case procPgrp
        case procSid
        case procTty
        case procUid
        case procRuid
        case procProc
        case procVector
        case procRgid
        case procGid
        case procPathname
        case procPidTd
        case procPgrpTd
        case procSidTd
        case procTtyTd
        case procUidTd
        case procRuidTd
        case procProcTd
        case procRgidTd
        case procGidTd
        case procFiledesc
        case procGroups
        case procStrings
        case procUmask
        case procCwd
        case procNfds
        case posixVersion
        case groups
        case jobControl
        case savedIDs
        case boottime
        case domainname
        case osreldate
        case bootfile
        case maxFD
        case maxUserProc
        case nodeKernIpc
        case msgmni
        case msgmnb
        case msgtql
        case msgmax
        case msgssz
        case msgseg
        case shmMax
        case shmMin
        case shmCount
        case shmAttachments
        case shmAll
        case maxSockbuf
        case somaxconn
        case soacceptqueue
        case semmni
        case semmns
        case semmnu
        case semmsl
        case semopm
        case semume
        case semvmx
        case semaem
        case psStrings
        case userStack
        case iovMax
        case hostUUID
        case random
        case ident
        case build
        case pidMax
        case devname
        case console
        case nodeKernFeatures
        #if NETWORK
        case inet
        #endif
        #if FFCLOCK
        case ffclock
        #endif
        case exterrStrings
        case capMode
        case capRights
        case sysVShm
        case sysVSem
        case sysVMsg
        case posixShm
        case nodeKernRacct
        case racct
        case nodeKernSched
        case cpuSetSize
        case cpuSetMinimum
        case schedName
        case schedAvailable
        #if FFCLOCK
        case nodeKernSysclock
        case nodeKernSysclockFfclock
        case ffclockVersion
        #endif
        case nodeKernSmp
        case smpMaxID
        case smpMaxCPUs
        case smpActive
        case smpCPUs
        case smpThreads
        case smpCores
        case guest
        case ccpu
        case fscale
        case cpuTime
        case cpuTimes
        case lastPID
        case hz
        case stackProt
        case maxThreads
        case maxStackSize
        case nodeKernThreads
        case threadLimit
        case nodeKernTimecounter
        case counterName
        case counterChoice
        case nodeCounters
        case nodeClock
        case counterHz
        case counterNow
        case counterMask
        case counterQuality
        case supportedArch
        case openFiles
        case disks
        case bootID
        case nodeKernSwiftBSD
        case smpFastCalls
        case smpDispatch
        case smpOverlap
        case nodeVm
        case vmTotal
        case loadavg
        case swapTotal
        case swapCount
        case swapInfo
        case firstSwap
        case maxUserWired
        case swapMax
        case dmmax
        case nodeVmStats
        case nodeVmStatsVm
        case active
        case inactive
        case wired
        case free
        case total
        case laundry
        case swapPagesIn
        case swapPagesOut
        case pageBytes
        case pageCache
        case userWire
        case faults
        case forks
        case vforks
        case rforks
        case forkPages
        case vforkPages
        case rforkPages
        case swapIn
        case swapOut
        case nodeVmStatsSys
        case switches
        case syscalls
        case traps
        case interrupts
        case swapReserved
        case domains
        case nodeVfs
        case rootMountHold
        case nodeVfsInotify
        case inotifyEvents
        case bufspace
        case userMount
        case nodeNet
        case nodeNetLocal
        case nodeNetLocalStream
        case localSendSpace
        case localReceiveSpace
        #if NETWORK
        case nodeNetInet
        case nodeNetInetIp
        case forward
        case sourceRoute
        case acceptSource
        case nodeNetInetIpPortrange
        case portFirst
        case portLast
        case nodeNetInetIcmp
        case broadcastEcho
        case dropRedirect
        case logRedirect
        case nodeNetInetTcp
        case tcpLog
        case tcpExtensions
        case tcpKeepalive
        case dropSynFin
        case nodeNetInetUdp
        case udpLog
        case nodeNetLink
        case nodeNetLinkEther
        case nodeNetLinkEtherInet
        case arpProxy
        case fibs
        case currentFib
        #endif
        case nodeHw
        case machine
        case model
        case ncpu
        case byteOrder
        case physMem
        case userMem
        case pagesize
        #if arch(x86_64)
        case floatingPoint
        #endif
        case arch
        case realMem
        case availPages
        case nodeHwBus
        case devctlQueue
        case busInfo
        case busDevices
        case busRman
        case pageSizes
        #if arch(x86_64)
        case cpuMHz
        #endif
        case nodeMachdep
        #if arch(x86_64)
        case tscFrequency
        #endif
        case wallClockLocal
        case timeZoneAdjustment
        case nodeUser
        case userCsPath
        case userBcBaseMax
        case userBcDimMax
        case userBcScaleMax
        case userBcStringMax
        case userCollWeightsMax
        case userExprNestMax
        case userLineMax
        case userReDupMax
        case userPosix2Version
        case userPosix2CBind
        case userPosix2CDev
        case userPosix2CharTerm
        case userPosix2FortDev
        case userPosix2FortRun
        case userPosix2Localedef
        case userPosix2SwDev
        case userPosix2Upe
        case userStreamMax
        case userTznameMax
        case localBase
        case nodePosix
        case rtAsynchronousIo
        case rtMappedFiles
        case rtMemlock
        case rtMemlockRange
        case rtMemoryProtection
        case rtMessagePassing
        case rtPrioritizedIo
        case rtPriorityScheduling
        case rtRealtimeSignals
        case rtSemaphores
        case rtFsync
        case rtSharedMemoryObjects
        case rtSynchronizedIo
        case rtTimers
        case rtAioListioMax
        case rtAioMax
        case rtAioPrioDeltaMax
        case rtDelaytimerMax
        case rtMqOpenMax
        case rtPagesize
        case rtRtsigMax
        case rtSemNsemsMax
        case rtSemValueMax
        case rtSigqueueMax
        case rtTimerMax
        case nodeSecurity
        case nodeSecurityJail
        case jailed
        case jailVnet
        case nodeSecurityJailParam
        case jailID
        case jailName
        case jailPath
        case nodeSecurityJailParamHost
        case jailHostname
        case jailPersist
        case jailDying
        case jailParent
        case nodeSecurityJailParamChildren
        case jailChildren
        case jailChildLimit
        case nodeSecurityJailParamIp4
        case jailIPv4
        case nodeSecurityJailParamIp6
        case jailIPv6
        case mac
        case macVersion
        case macLabeled
        case ifoff
        case ifoffEnabled
        case ifoffLoop
        case ifoffOther
        case ifoffBPF
        #if MAC_BIBA
        case biba
        case bibaEnabled
        #endif
        case nodeSecurityBsd
        case seeUIDs
        case seeGIDs
        case seeJails
        case mapAtZero

        func withInfo<T>(_ body: (UInt64, String, String) -> T) -> T {
            switch self {
            case .nodeKern: body(0x001, "kern", "Kernel configuration and statistics")
            case .ostype: body(0x001_001, "kern.ostype", "Operating system type")
            case .release: body(0x001_002, "kern.osrelease", "Operating system release")
            case .osRevision: body(0x001_003, "kern.osrevision", "Operating system revision")
            case .version: body(0x001_004, "kern.version", "Kernel version")
            case .maxProc: body(0x001_006, "kern.maxproc", "Maximum number of processes")
            case .maxFiles: body(0x001_007, "kern.maxfiles", "System-wide open file limit")
            case .argMax: body(0x001_008, "kern.argmax", "Maximum argument bytes for exec")
            case .secureLevel: body(0x001_009, "kern.securelevel", "System security level")
            case .hostname: body(0x001_00a, "kern.hostname", "System host name")
            case .hostID: body(0x001_00b, "kern.hostid", "Host ID")
            case .clockrate: body(0x001_00c, "kern.clockrate", "System and statistics clock rates")
            case .nodeProc: body(0x001_00e, "kern.proc", "Process table")
            case .procAll: body(0x001_00e_000, "kern.proc.all", "Process table")
            case .procPid: body(0x001_00e_001, "kern.proc.pid", "Process table")
            case .procPgrp: body(0x001_00e_002, "kern.proc.pgrp", "Process table")
            case .procSid: body(0x001_00e_003, "kern.proc.sid", "Process table")
            case .procTty: body(0x001_00e_004, "kern.proc.tty", "Process table")
            case .procUid: body(0x001_00e_005, "kern.proc.uid", "Process table")
            case .procRuid: body(0x001_00e_006, "kern.proc.ruid", "Process table")
            case .procProc: body(0x001_00e_008, "kern.proc.proc", "Process table")
            case .procVector: body(0x001_00e_009, "kern.proc.sv_name", "Process syscall vector name (ABI type)")
            case .procRgid: body(0x001_00e_00a, "kern.proc.rgid", "Process table")
            case .procGid: body(0x001_00e_00b, "kern.proc.gid", "Process table")
            case .procPathname: body(0x001_00e_00c, "kern.proc.pathname", "Process executable path")
            case .procPidTd: body(0x001_00e_011, "kern.proc.pid_td", "Process table")
            case .procPgrpTd: body(0x001_00e_012, "kern.proc.pgrp_td", "Process table")
            case .procSidTd: body(0x001_00e_013, "kern.proc.sid_td", "Process table")
            case .procTtyTd: body(0x001_00e_014, "kern.proc.tty_td", "Process table")
            case .procUidTd: body(0x001_00e_015, "kern.proc.uid_td", "Process table")
            case .procRuidTd: body(0x001_00e_016, "kern.proc.ruid_td", "Process table")
            case .procProcTd: body(0x001_00e_018, "kern.proc.proc_td", "Process table")
            case .procRgidTd: body(0x001_00e_01a, "kern.proc.rgid_td", "Process table")
            case .procGidTd: body(0x001_00e_01b, "kern.proc.gid_td", "Process table")
            case .procFiledesc: body(0x001_00e_021, "kern.proc.filedesc", "Open file descriptors")
            case .procGroups: body(0x001_00e_022, "kern.proc.groups", "Process groups")
            case .procStrings: body(0x001_00e_026, "kern.proc.ps_strings", "Process ps_strings location")
            case .procUmask: body(0x001_00e_027, "kern.proc.umask", "Process umask")
            case .procCwd: body(0x001_00e_02a, "kern.proc.cwd", "Process current working directory")
            case .procNfds: body(0x001_00e_02b, "kern.proc.nfds", "Number of open file descriptors")
            case .posixVersion: body(0x001_011, "kern.posix1version", "POSIX version")
            case .groups: body(0x001_012, "kern.ngroups", "Maximum supplementary groups per process")
            case .jobControl: body(0x001_013, "kern.job_control", "Job control supported")
            case .savedIDs: body(0x001_014, "kern.saved_ids", "Saved user and group IDs supported")
            case .boottime: body(0x001_015, "kern.boottime", "System boot time")
            case .domainname: body(0x001_016, "kern.domainname", "Name of the current YP/NIS domain")
            case .osreldate: body(0x001_018, "kern.osreldate", "Kernel version number")
            case .bootfile: body(0x001_01a, "kern.bootfile", "Path of the booted kernel")
            case .maxFD: body(0x001_01b, "kern.maxfilesperproc", "Open file limit per process")
            case .maxUserProc: body(0x001_01c, "kern.maxprocperuid", "Process limit per user")
            case .nodeKernIpc: body(0x001_01e, "kern.ipc", "Interprocess communication")
            case .msgmni: body(0x001_01e_400, "kern.ipc.msgmni", "System V message queue limit")
            case .msgmnb: body(0x001_01e_401, "kern.ipc.msgmnb", "Maximum bytes per queue")
            case .msgtql: body(0x001_01e_402, "kern.ipc.msgtql", "System V message count limit")
            case .msgmax: body(0x001_01e_403, "kern.ipc.msgmax", "Maximum message size in bytes")
            case .msgssz: body(0x001_01e_404, "kern.ipc.msgssz", "Message segment size in bytes")
            case .msgseg: body(0x001_01e_405, "kern.ipc.msgseg", "Number of message segments")
            case .shmMax: body(0x001_01e_406, "kern.ipc.shmmax", "Maximum shared memory segment size in bytes")
            case .shmMin: body(0x001_01e_407, "kern.ipc.shmmin", "Minimum shared memory segment size in bytes")
            case .shmCount: body(0x001_01e_408, "kern.ipc.shmmni", "Maximum number of shared memory segments")
            case .shmAttachments: body(0x001_01e_409, "kern.ipc.shmseg", "Shared memory attachments per process")
            case .shmAll: body(0x001_01e_40a, "kern.ipc.shmall", "Shared memory page limit")
            case .maxSockbuf: body(0x001_01e_40b, "kern.ipc.maxsockbuf", "Maximum local socket buffer size")
            case .somaxconn: body(0x001_01e_40c, "kern.ipc.somaxconn", "Maximum socket listen backlog")
            case .soacceptqueue: body(0x001_01e_40d, "kern.ipc.soacceptqueue", "Maximum socket listen backlog")
            case .semmni: body(0x001_01e_40e, "kern.ipc.semmni", "Semaphore identifier limit")
            case .semmns: body(0x001_01e_40f, "kern.ipc.semmns", "Total number of semaphores")
            case .semmnu: body(0x001_01e_410, "kern.ipc.semmnu", "Number of semaphore undo structures")
            case .semmsl: body(0x001_01e_411, "kern.ipc.semmsl", "Maximum semaphores per set")
            case .semopm: body(0x001_01e_412, "kern.ipc.semopm", "Maximum operations per semop call")
            case .semume: body(0x001_01e_413, "kern.ipc.semume", "Maximum undo entries per process")
            case .semvmx: body(0x001_01e_414, "kern.ipc.semvmx", "Maximum semaphore value")
            case .semaem: body(0x001_01e_415, "kern.ipc.semaem", "Maximum adjustment on exit")
            case .psStrings: body(0x001_020, "kern.ps_strings", "Address of process argument information")
            case .userStack: body(0x001_021, "kern.usrstack", "Top of initial user stack")
            case .iovMax: body(0x001_023, "kern.iov_max", "Maximum I/O vectors per call")
            case .hostUUID: body(0x001_024, "kern.hostuuid", "Host UUID")
            case .random: body(0x001_025, "kern.arandom", "Random bytes")
            case .ident: body(0x001_400, "kern.ident", "Kernel identifier")
            case .build: body(0x001_401, "kern.build_id", "Kernel build identifier")
            case .pidMax: body(0x001_402, "kern.pid_max", "Largest process ID")
            case .devname: body(0x001_403, "kern.devname", "Device name for a device number")
            case .console: body(0x001_404, "kern.console", "Active and available console devices")
            case .nodeKernFeatures: body(0x001_405, "kern.features", "Kernel features")
            #if NETWORK
            case .inet: body(0x001_405_400, "kern.features.inet", "IPv4 supported")
            #endif
            #if FFCLOCK
            case .ffclock: body(0x001_405_401, "kern.features.ffclock", "Feed-forward clock support")
            #endif
            case .exterrStrings: body(0x001_405_402, "kern.features.exterr_strings", "Extended error strings supported")
            case .capMode: body(0x001_405_403, "kern.features.security_capability_mode", "Capability mode supported")
            case .capRights: body(0x001_405_404, "kern.features.security_capabilities", "Capability rights supported")
            case .sysVShm: body(0x001_405_405, "kern.features.sysv_shm", "System V shared memory support")
            case .sysVSem: body(0x001_405_406, "kern.features.sysv_sem", "System V semaphore support")
            case .sysVMsg: body(0x001_405_407, "kern.features.sysv_msg", "System V message queue support")
            case .posixShm: body(0x001_405_408, "kern.features.posix_shm", "POSIX shared memory support")
            case .nodeKernRacct: body(0x001_406, "kern.racct", "kern.racct settings")
            case .racct: body(0x001_406_400, "kern.racct.enable", "Resource accounting enabled")
            case .nodeKernSched: body(0x001_407, "kern.sched", "Scheduler settings")
            case .cpuSetSize: body(0x001_407_400, "kern.sched.cpusetsize", "Size of a CPU set in bytes")
            case .cpuSetMinimum: body(0x001_407_401, "kern.sched.cpusetsizemin", "Minimum CPU mask size in bytes")
            case .schedName: body(0x001_407_402, "kern.sched.name", "Scheduler name")
            case .schedAvailable: body(0x001_407_403, "kern.sched.available", "Available kernel schedulers")
            #if FFCLOCK
            case .nodeKernSysclock: body(0x001_408, "kern.sysclock", "kern.sysclock settings")
            case .nodeKernSysclockFfclock: body(0x001_408_400, "kern.sysclock.ffclock", "kern.sysclock.ffclock settings")
            case .ffclockVersion: body(0x001_408_400_400, "kern.sysclock.ffclock.version", "Feed-forward clock version")
            #endif
            case .nodeKernSmp: body(0x001_409, "kern.smp", "Multiprocessor configuration")
            case .smpMaxID: body(0x001_409_400, "kern.smp.maxid", "Highest CPU ID")
            case .smpMaxCPUs: body(0x001_409_401, "kern.smp.maxcpus", "Maximum supported CPU count")
            case .smpActive: body(0x001_409_402, "kern.smp.active", "Multiple CPUs active")
            case .smpCPUs: body(0x001_409_403, "kern.smp.cpus", "Number of online CPUs")
            case .smpThreads: body(0x001_409_404, "kern.smp.threads_per_core", "Threads per virtual core")
            case .smpCores: body(0x001_409_405, "kern.smp.cores", "Number of virtual cores")
            case .guest: body(0x001_40a, "kern.vm_guest", "Virtual machine environment")
            case .ccpu: body(0x001_40b, "kern.ccpu", "CPU usage decay constant")
            case .fscale: body(0x001_40c, "kern.fscale", "Fixed point scale factor")
            case .cpuTime: body(0x001_40d, "kern.cp_time", "Aggregate CPU time by state in statistics ticks")
            case .cpuTimes: body(0x001_40e, "kern.cp_times", "Per-CPU time by state in statistics ticks")
            case .lastPID: body(0x001_40f, "kern.lastpid", "Most recently allocated process ID")
            case .hz: body(0x001_420, "kern.hz", "System timer frequency in Hz")
            case .stackProt: body(0x001_421, "kern.stackprot", "Default stack protection flags")
            case .maxThreads: body(0x001_422, "kern.maxthread", "System thread limit")
            case .maxStackSize: body(0x001_423, "kern.maxssiz", "Maximum process stack size in bytes")
            case .nodeKernThreads: body(0x001_442, "kern.threads", "Thread limits")
            case .threadLimit: body(0x001_442_400, "kern.threads.max_threads_per_proc", "Upper bound on threads in a single process")
            case .nodeKernTimecounter: body(0x001_443, "kern.timecounter", "System time counters")
            case .counterName: body(0x001_443_400, "kern.timecounter.hardware", "Active time counter")
            case .counterChoice: body(0x001_443_401, "kern.timecounter.choice", "Available time counters and their quality")
            case .nodeCounters: body(0x001_443_402, "kern.timecounter.tc", "Time counters")
            #if arch(x86_64)
            case .nodeClock: body(0x001_443_402_400, "kern.timecounter.tc.TSC", "Active time counter")
            case .counterHz: body(0x001_443_402_400_400, "kern.timecounter.tc.TSC.frequency", "Counter frequency in Hz")
            case .counterNow: body(0x001_443_402_400_401, "kern.timecounter.tc.TSC.counter", "Current low 32 bits of counter")
            case .counterMask: body(0x001_443_402_400_402, "kern.timecounter.tc.TSC.mask", "Counter bit mask")
            case .counterQuality: body(0x001_443_402_400_403, "kern.timecounter.tc.TSC.quality", "Counter selection priority")
            #else
            case .nodeClock: body(0x001_443_402_400, "kern.timecounter.tc.ARM MPCore Timecounter", "Active time counter")
            case .counterHz: body(0x001_443_402_400_400, "kern.timecounter.tc.ARM MPCore Timecounter.frequency", "Counter frequency in Hz")
            case .counterNow: body(0x001_443_402_400_401, "kern.timecounter.tc.ARM MPCore Timecounter.counter", "Current low 32 bits of counter")
            case .counterMask: body(0x001_443_402_400_402, "kern.timecounter.tc.ARM MPCore Timecounter.mask", "Counter bit mask")
            case .counterQuality: body(0x001_443_402_400_403, "kern.timecounter.tc.ARM MPCore Timecounter.quality", "Counter selection priority")
            #endif
            case .supportedArch: body(0x001_444, "kern.supported_archs", "Supported executable architectures")
            case .openFiles: body(0x001_445, "kern.openfiles", "Allocated open file descriptions")
            case .disks: body(0x001_446, "kern.disks", "Attached block device names")
            case .bootID: body(0x001_447, "kern.boot_id", "Random boot ID")
            case .nodeKernSwiftBSD: body(0x001_ff0, "kern.swiftbsd", "SwiftBSD diagnostics")
            case .smpFastCalls: body(0x001_ff0_400, "kern.swiftbsd.smp_fastcalls", "Per-CPU syscalls handled in worker batches")
            case .smpOverlap: body(0x001_ff0_402, "kern.swiftbsd.smp_overlap", "Overlapping VM edits, reads, writes and mixed work")
            case .smpDispatch: body(0x001_ff0_401, "kern.swiftbsd.smp_dispatch", "Ordinary syscall entries by CPU and syscall number")
            case .nodeVm: body(0x002, "vm", "Virtual memory")
            case .vmTotal: body(0x002_001, "vm.vmtotal", "Virtual memory totals and scheduler queues")
            case .loadavg: body(0x002_002, "vm.loadavg", "Load averages over 1, 5 and 15 minutes")
            case .swapTotal: body(0x002_400, "vm.swap_total", "Configured swap space in bytes")
            case .swapCount: body(0x002_401, "vm.nswapdev", "Number of swap devices")
            case .swapInfo: body(0x002_402, "vm.swap_info", "Swap device information by index")
            case .firstSwap: body(0x002_402_000, "vm.swap_info.0", "First swap device")
            case .maxUserWired: body(0x002_403, "vm.max_user_wired", "User wiring limit in pages")
            case .swapMax: body(0x002_404, "vm.swap_maxpages", "Maximum usable swap pages")
            case .dmmax: body(0x002_405, "vm.dmmax", "Swap allocation block size in pages")
            case .nodeVmStats: body(0x002_406, "vm.stats", "Virtual memory statistics")
            case .nodeVmStatsVm: body(0x002_406_400, "vm.stats.vm", "Virtual memory counters")
            case .active: body(0x002_406_400_400, "vm.stats.vm.v_active_count", "Active pages")
            case .inactive: body(0x002_406_400_401, "vm.stats.vm.v_inactive_count", "Inactive pages")
            case .wired: body(0x002_406_400_402, "vm.stats.vm.v_wire_count", "Wired pages")
            case .free: body(0x002_406_400_403, "vm.stats.vm.v_free_count", "Free pages")
            case .total: body(0x002_406_400_404, "vm.stats.vm.v_page_count", "Managed physical pages")
            case .laundry: body(0x002_406_400_405, "vm.stats.vm.v_laundry_count", "Pages waiting for cleaning")
            case .swapPagesIn: body(0x002_406_400_406, "vm.stats.vm.v_swappgsin", "Pages read from swap")
            case .swapPagesOut: body(0x002_406_400_407, "vm.stats.vm.v_swappgsout", "Pages written to swap")
            case .pageBytes: body(0x002_406_400_408, "vm.stats.vm.v_page_size", "Bytes per virtual memory page")
            case .pageCache: body(0x002_406_400_409, "vm.stats.vm.v_cache_count", "Pages in the legacy cache queue")
            case .userWire: body(0x002_406_400_40a, "vm.stats.vm.v_user_wire_count", "User-wired pages")
            case .faults: body(0x002_406_400_40b, "vm.stats.vm.v_vm_faults", "Page faults")
            case .forks: body(0x002_406_400_40c, "vm.stats.vm.v_forks", "Fork calls creating processes")
            case .vforks: body(0x002_406_400_40d, "vm.stats.vm.v_vforks", "Virtual memory sharing forks")
            case .rforks: body(0x002_406_400_40e, "vm.stats.vm.v_rforks", "Other process creations")
            case .forkPages: body(0x002_406_400_40f, "vm.stats.vm.v_forkpages", "Data and stack pages at fork")
            case .vforkPages: body(0x002_406_400_410, "vm.stats.vm.v_vforkpages", "Data and stack pages at vfork")
            case .rforkPages: body(0x002_406_400_411, "vm.stats.vm.v_rforkpages", "Data and stack pages at rfork")
            case .swapIn: body(0x002_406_400_412, "vm.stats.vm.v_swapin", "Swap read operations")
            case .swapOut: body(0x002_406_400_413, "vm.stats.vm.v_swapout", "Swap write operations")
            case .nodeVmStatsSys: body(0x002_406_401, "vm.stats.sys", "System statistics")
            case .switches: body(0x002_406_401_400, "vm.stats.sys.v_swtch", "Context switches")
            case .syscalls: body(0x002_406_401_401, "vm.stats.sys.v_syscall", "System calls")
            case .traps: body(0x002_406_401_402, "vm.stats.sys.v_trap", "Traps")
            case .interrupts: body(0x002_406_401_403, "vm.stats.sys.v_intr", "Hardware interrupts")
            case .swapReserved: body(0x002_407, "vm.swap_reserved", "Bytes reserved for swap backing")
            case .domains: body(0x002_408, "vm.ndomains", "Number of memory domains")
            case .nodeVfs: body(0x003, "vfs", "File systems")
            case .rootMountHold: body(0x003_400, "vfs.root_mount_hold", "Outstanding root mount holds")
            case .nodeVfsInotify: body(0x003_401, "vfs.inotify", "vfs.inotify settings")
            case .inotifyEvents: body(0x003_401_400, "vfs.inotify.max_queued_events", "Maximum queued events per inotify instance")
            case .bufspace: body(0x003_402, "vfs.bufspace", "Bytes in filesystem buffers")
            case .userMount: body(0x003_403, "vfs.usermount", "Allow unprivileged mounts")
            case .nodeNet: body(0x004, "net", "Networking")
            case .nodeNetLocal: body(0x004_001, "net.local", "net.local settings")
            case .nodeNetLocalStream: body(0x004_001_001, "net.local.stream", "net.local.stream settings")
            case .localSendSpace: body(0x004_001_001_400, "net.local.stream.sendspace", "Local stream send buffer size")
            case .localReceiveSpace: body(0x004_001_001_401, "net.local.stream.recvspace", "Local stream receive buffer size")
            #if NETWORK
            case .nodeNetInet: body(0x004_002, "net.inet", "net.inet settings")
            case .nodeNetInetIp: body(0x004_002_000, "net.inet.ip", "net.inet.ip settings")
            case .forward: body(0x004_002_000_001, "net.inet.ip.forwarding", "IPv4 forwarding enabled")
            case .sourceRoute: body(0x004_002_000_008, "net.inet.ip.sourceroute", "Forward source-routed packets")
            case .acceptSource: body(0x004_002_000_00d, "net.inet.ip.accept_sourceroute", "Accept source-routed packets")
            case .nodeNetInetIpPortrange: body(0x004_002_000_400, "net.inet.ip.portrange", "net.inet.ip.portrange settings")
            case .portFirst: body(0x004_002_000_400_400, "net.inet.ip.portrange.first", "First ephemeral port")
            case .portLast: body(0x004_002_000_400_401, "net.inet.ip.portrange.last", "Last ephemeral port")
            case .nodeNetInetIcmp: body(0x004_002_001, "net.inet.icmp", "net.inet.icmp settings")
            case .broadcastEcho: body(0x004_002_001_400, "net.inet.icmp.bmcastecho", "Answer broadcast echo requests")
            case .dropRedirect: body(0x004_002_001_401, "net.inet.icmp.drop_redirect", "Discard ICMP redirects")
            case .logRedirect: body(0x004_002_001_402, "net.inet.icmp.log_redirect", "Log ICMP redirects")
            case .nodeNetInetTcp: body(0x004_002_006, "net.inet.tcp", "net.inet.tcp settings")
            case .tcpLog: body(0x004_002_006_400, "net.inet.tcp.log_in_vain", "Log TCP connections to closed ports")
            case .tcpExtensions: body(0x004_002_006_401, "net.inet.tcp.rfc1323", "TCP window scaling and timestamps enabled")
            case .tcpKeepalive: body(0x004_002_006_402, "net.inet.tcp.always_keepalive", "TCP keepalive enabled by default")
            case .dropSynFin: body(0x004_002_006_403, "net.inet.tcp.drop_synfin", "Drop TCP packets with SYN and FIN set")
            case .nodeNetInetUdp: body(0x004_002_011, "net.inet.udp", "net.inet.udp settings")
            case .udpLog: body(0x004_002_011_400, "net.inet.udp.log_in_vain", "Log UDP datagrams to closed ports")
            case .nodeNetLink: body(0x004_012, "net.link", "net.link settings")
            case .nodeNetLinkEther: body(0x004_012_400, "net.link.ether", "net.link.ether settings")
            case .nodeNetLinkEtherInet: body(0x004_012_400_400, "net.link.ether.inet", "net.link.ether.inet settings")
            case .arpProxy: body(0x004_012_400_400_400, "net.link.ether.inet.proxyall", "Proxy ARP enabled on all interfaces")
            case .fibs: body(0x004_400, "net.fibs", "Number of routing tables")
            case .currentFib: body(0x004_401, "net.my_fibnum", "Current routing table number")
            #endif
            case .nodeHw: body(0x006, "hw", "Hardware information")
            case .machine: body(0x006_001, "hw.machine", "Machine class")
            case .model: body(0x006_002, "hw.model", "Processor model")
            case .ncpu: body(0x006_003, "hw.ncpu", "Number of CPUs available to user threads")
            case .byteOrder: body(0x006_004, "hw.byteorder", "Machine byte order")
            case .physMem: body(0x006_005, "hw.physmem", "Managed physical memory in bytes")
            case .userMem: body(0x006_006, "hw.usermem", "Non-wired physical memory in bytes")
            case .pagesize: body(0x006_007, "hw.pagesize", "Page size in bytes")
            #if arch(x86_64)
            case .floatingPoint: body(0x006_00a, "hw.floatingpoint", "Hardware floating point supported")
            #endif
            case .arch: body(0x006_00b, "hw.machine_arch", "Machine architecture")
            case .realMem: body(0x006_00c, "hw.realmem", "Firmware-reported memory in bytes")
            case .availPages: body(0x006_400, "hw.availpages", "Managed physical pages")
            case .nodeHwBus: body(0x006_401, "hw.bus", "hw.bus settings")
            case .devctlQueue: body(0x006_401_400, "hw.bus.devctl_queue", "Device notification queue length")
            case .busInfo: body(0x006_401_401, "hw.bus.info", "Bus-related data")
            case .busDevices: body(0x006_401_402, "hw.bus.devices", "System device tree")
            case .busRman: body(0x006_401_403, "hw.bus.rman", "Kernel resource managers")
            case .pageSizes: body(0x006_410, "hw.pagesizes", "Supported virtual memory page sizes in bytes")
            #if arch(x86_64)
            case .cpuMHz: body(0x006_411, "hw.clockrate", "CPU instruction clock rate")
            #endif
            case .nodeMachdep: body(0x007, "machdep", "Machine-dependent settings")
            #if arch(x86_64)
            case .tscFrequency: body(0x007_400, "machdep.tsc_freq", "Time stamp counter frequency in Hz")
            #endif
            case .wallClockLocal: body(0x007_401, "machdep.wall_cmos_clock", "RTC stores local time")
            case .timeZoneAdjustment: body(0x007_402, "machdep.adjkerntz", "Local time offset applied to the RTC")
            case .nodeUser: body(0x008, "user", "User environment limits")
            case .userCsPath: body(0x008_001, "user.cs_path", "Standard utility search path")
            case .userBcBaseMax: body(0x008_002, "user.bc_base_max", "Maximum input and output base for bc")
            case .userBcDimMax: body(0x008_003, "user.bc_dim_max", "Largest array supported by bc")
            case .userBcScaleMax: body(0x008_004, "user.bc_scale_max", "Maximum scale for bc")
            case .userBcStringMax: body(0x008_005, "user.bc_string_max", "Maximum string length for bc")
            case .userCollWeightsMax: body(0x008_006, "user.coll_weights_max", "Maximum collation weights per locale entry")
            case .userExprNestMax: body(0x008_007, "user.expr_nest_max", "Maximum expression nesting depth")
            case .userLineMax: body(0x008_008, "user.line_max", "Maximum text utility input line length")
            case .userReDupMax: body(0x008_009, "user.re_dup_max", "Maximum repetition count in regular expressions")
            case .userPosix2Version: body(0x008_00a, "user.posix2_version", "POSIX.2 version")
            case .userPosix2CBind: body(0x008_00b, "user.posix2_c_bind", "C language bindings support")
            case .userPosix2CDev: body(0x008_00c, "user.posix2_c_dev", "C development utilities support")
            case .userPosix2CharTerm: body(0x008_00d, "user.posix2_char_term", "Character terminal support")
            case .userPosix2FortDev: body(0x008_00e, "user.posix2_fort_dev", "Fortran development support")
            case .userPosix2FortRun: body(0x008_00f, "user.posix2_fort_run", "Fortran runtime support")
            case .userPosix2Localedef: body(0x008_010, "user.posix2_localedef", "Locale creation support")
            case .userPosix2SwDev: body(0x008_011, "user.posix2_sw_dev", "Software development utilities support")
            case .userPosix2Upe: body(0x008_012, "user.posix2_upe", "User portability utilities support")
            case .userStreamMax: body(0x008_013, "user.stream_max", "Minimum supported open stream limit")
            case .userTznameMax: body(0x008_014, "user.tzname_max", "Maximum time zone name length")
            case .localBase: body(0x008_015, "user.localbase", "Local software prefix")
            case .nodePosix: body(0x009, "p1003_1b", "POSIX real-time features and limits")
            case .rtAsynchronousIo: body(0x009_001, "p1003_1b.asynchronous_io", "Asynchronous I/O")
            case .rtMappedFiles: body(0x009_002, "p1003_1b.mapped_files", "Memory mapped files")
            case .rtMemlock: body(0x009_003, "p1003_1b.memlock", "Process memory locking option")
            case .rtMemlockRange: body(0x009_004, "p1003_1b.memlock_range", "Memory range locking option")
            case .rtMemoryProtection: body(0x009_005, "p1003_1b.memory_protection", "Memory protection option")
            case .rtMessagePassing: body(0x009_006, "p1003_1b.message_passing", "POSIX message queues")
            case .rtPrioritizedIo: body(0x009_007, "p1003_1b.prioritized_io", "Prioritized I/O")
            case .rtPriorityScheduling: body(0x009_008, "p1003_1b.priority_scheduling", "Priority scheduling")
            case .rtRealtimeSignals: body(0x009_009, "p1003_1b.realtime_signals", "Real-time signals")
            case .rtSemaphores: body(0x009_00a, "p1003_1b.semaphores", "POSIX semaphores")
            case .rtFsync: body(0x009_00b, "p1003_1b.fsync", "File synchronization")
            case .rtSharedMemoryObjects: body(0x009_00c, "p1003_1b.shared_memory_objects", "POSIX shared memory")
            case .rtSynchronizedIo: body(0x009_00d, "p1003_1b.synchronized_io", "Synchronized I/O option")
            case .rtTimers: body(0x009_00e, "p1003_1b.timers", "POSIX timers")
            case .rtAioListioMax: body(0x009_00f, "p1003_1b.aio_listio_max", "Maximum list I/O requests")
            case .rtAioMax: body(0x009_010, "p1003_1b.aio_max", "Maximum outstanding asynchronous I/O requests")
            case .rtAioPrioDeltaMax: body(0x009_011, "p1003_1b.aio_prio_delta_max", "Maximum asynchronous I/O priority adjustment")
            case .rtDelaytimerMax: body(0x009_012, "p1003_1b.delaytimer_max", "Maximum timer overrun count")
            case .rtMqOpenMax: body(0x009_013, "p1003_1b.mq_open_max", "Maximum open message queue descriptors")
            case .rtPagesize: body(0x009_014, "p1003_1b.pagesize", "Page size in bytes")
            case .rtRtsigMax: body(0x009_015, "p1003_1b.rtsig_max", "Number of real-time signals")
            case .rtSemNsemsMax: body(0x009_016, "p1003_1b.sem_nsems_max", "POSIX semaphore objects")
            case .rtSemValueMax: body(0x009_017, "p1003_1b.sem_value_max", "Maximum POSIX semaphore value")
            case .rtSigqueueMax: body(0x009_018, "p1003_1b.sigqueue_max", "Queued signal limit")
            case .rtTimerMax: body(0x009_019, "p1003_1b.timer_max", "Timer slots including interval timers")
            case .nodeSecurity: body(0x400, "security", "Security policies")
            case .nodeSecurityJail: body(0x400_400, "security.jail", "Jail settings")
            case .jailed: body(0x400_400_400, "security.jail.jailed", "Running in a jail")
            case .jailVnet: body(0x400_400_401, "security.jail.vnet", "Private network stack for this jail")
            case .nodeSecurityJailParam: body(0x400_400_402, "security.jail.param", "Supported jail parameters")
            case .jailID: body(0x400_400_402_001, "security.jail.param.jid", "Jail identifier")
            case .jailName: body(0x400_400_402_002, "security.jail.param.name", "Jail name")
            case .jailPath: body(0x400_400_402_003, "security.jail.param.path", "Jail root path")
            case .nodeSecurityJailParamHost: body(0x400_400_402_004, "security.jail.param.host", "security.jail.param.host settings")
            case .jailHostname: body(0x400_400_402_004_001, "security.jail.param.host.hostname", "Jail host name")
            case .jailPersist: body(0x400_400_402_005, "security.jail.param.persist", "Keep jail after its last process exits")
            case .jailDying: body(0x400_400_402_006, "security.jail.param.dying", "Jail pending removal")
            case .jailParent: body(0x400_400_402_007, "security.jail.param.parent", "Parent jail identifier")
            case .nodeSecurityJailParamChildren: body(0x400_400_402_008, "security.jail.param.children", "security.jail.param.children settings")
            case .jailChildren: body(0x400_400_402_008_001, "security.jail.param.children.cur", "Number of child jails")
            case .jailChildLimit: body(0x400_400_402_008_002, "security.jail.param.children.max", "Maximum number of child jails")
            case .nodeSecurityJailParamIp4: body(0x400_400_402_00a, "security.jail.param.ip4", "security.jail.param.ip4 settings")
            case .jailIPv4: body(0x400_400_402_00a_001, "security.jail.param.ip4.addr", "Jail IPv4 addresses")
            case .nodeSecurityJailParamIp6: body(0x400_400_402_00b, "security.jail.param.ip6", "security.jail.param.ip6 settings")
            case .jailIPv6: body(0x400_400_402_00b_001, "security.jail.param.ip6.addr", "Jail IPv6 addresses")
            case .mac: body(0x400_401, "security.mac", "Mandatory access control")
            case .macVersion: body(0x400_401_400, "security.mac.version", "MAC framework version")
            case .macLabeled: body(0x400_401_401, "security.mac.labeled", "Labeled object classes")
            case .ifoff: body(0x400_401_402, "security.mac.ifoff", "MAC interface policy")
            case .ifoffEnabled: body(0x400_401_402_400, "security.mac.ifoff.enabled", "Interface policy enabled")
            case .ifoffLoop: body(0x400_401_402_401, "security.mac.ifoff.lo_enabled", "Permit loopback traffic")
            case .ifoffOther: body(0x400_401_402_402, "security.mac.ifoff.other_enabled", "Permit non-loopback traffic")
            case .ifoffBPF: body(0x400_401_402_403, "security.mac.ifoff.bpfrecv_enabled", "Permit packet filter reception")
            #if MAC_BIBA
            case .biba: body(0x400_401_403, "security.mac.biba", "Biba integrity policy")
            case .bibaEnabled: body(0x400_401_403_400, "security.mac.biba.enabled", "Biba policy enabled")
            #endif
            case .nodeSecurityBsd: body(0x400_402, "security.bsd", "security.bsd settings")
            case .seeUIDs: body(0x400_402_001, "security.bsd.see_other_uids", "Show processes belonging to other users")
            case .seeGIDs: body(0x400_402_002, "security.bsd.see_other_gids", "Show processes belonging to other groups")
            case .seeJails: body(0x400_402_003, "security.bsd.see_jail_proc", "Show processes in child jails")
            case .mapAtZero: body(0x400_402_400, "security.bsd.map_at_zero", "Allow user mappings at address zero")
            }
        }

        var directory: Bool {
            switch self {
            case .nodeKern, .nodeProc: true
            case .nodeKernIpc: true
            case .nodeKernFeatures: true
            case .nodeKernRacct: true
            case .nodeKernSched: true
            #if FFCLOCK
            case .nodeKernSysclock: true
            case .nodeKernSysclockFfclock: true
            #endif
            case .nodeKernSmp: true
            case .nodeKernSwiftBSD: true
            case .nodeKernThreads: true
            case .nodeKernTimecounter, .nodeCounters, .nodeClock, .nodeMachdep: true
            case .nodeVm: true
            case .nodeVmStats: true
            case .nodeVmStatsVm, .nodeVmStatsSys: true
            case .nodeVfs: true
            case .nodeVfsInotify: true
            case .nodeNet: true
            case .nodeNetLocal: true
            case .nodeNetLocalStream: true
            #if NETWORK
            case .nodeNetInet: true
            case .nodeNetInetIp: true
            case .nodeNetInetIpPortrange: true
            case .nodeNetInetIcmp: true
            case .nodeNetInetTcp: true
            case .nodeNetInetUdp: true
            case .nodeNetLink: true
            case .nodeNetLinkEther: true
            case .nodeNetLinkEtherInet: true
            #endif
            case .nodeHw: true
            case .nodeHwBus: true
            case .nodeUser, .nodePosix: true
            case .nodeSecurity: true
            case .nodeSecurityJail: true
            case .nodeSecurityJailParam: true
            case .nodeSecurityJailParamHost: true
            case .nodeSecurityJailParamChildren: true
            case .nodeSecurityJailParamIp4: true
            case .nodeSecurityJailParamIp6: true
            case .mac: true
            case .ifoff: true
            #if MAC_BIBA
            case .biba: true
            #endif
            case .nodeSecurityBsd: true
            default: false
            }
        }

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

        // Compare the signed, 32-bit components supplied by libc without
        // truncating them to our internal OIDs. A strict prefix precedes
        // its descendants, including a child numbered zero.
        private func compare(_ mib: Span<UInt8>) -> Int {
            let path = withInfo { path, _, _ in path }
            let count = Self.depth(path)
            for i in 0..<min(count, mib.count / 4) {
                let field = (path >> (12 * (count - 1 - i))) & 0xfff
                let j = i * 4
                let low = UInt32(mib[j]) | UInt32(mib[j + 1]) << 8
                let high = UInt32(mib[j + 2]) | UInt32(mib[j + 3]) << 8
                let cursor = Int32(bitPattern: low | high << 16)
                if cursor < 0 || field > UInt64(cursor) { return 1 }
                if field < UInt64(cursor) { return -1 }
            }
            return count - mib.count / 4
        }

        static func depth(_ path: UInt64) -> Int {
            (64 - path.leadingZeroBitCount + 11) / 12
        }

        // No heap-backed CaseIterable array in the freestanding kernel.
        private static let count: Int = {
            var n = 0
            while Key(rawValue: n) != nil { n += 1 }
            return n
        }()

        var available: Bool {
            if self == .ifoff || ifoffSetting { return MACInterface.active != nil }
            return true
        }

        // NEXT walks readable leaves, NEXTNOSKIP also walks directories.
        // A numeric suffix on swap_info is a handler argument, not a
        // registered child. Keep it addressable but out of both walks.
        static func indexed(_ mib: Span<UInt8>, next: Bool = false, nodes: Bool = false) -> Key? {
            var lo = 0, hi = count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                guard let key = Key(rawValue: mid) else { return nil }
                let order = key.compare(mib)
                if order < 0 || (next && order == 0) { lo = mid + 1 }
                else { hi = mid }
            }
            if !next {
                guard let key = Key(rawValue: lo), key.compare(mib) == 0 else { return nil }
                return key
            }
            while let key = Key(rawValue: lo) {
                if key.available && key != .firstSwap && (nodes || !key.directory) { return key }
                lo += 1
            }
            return nil
        }

        // Keep NAME2OID and __sysctlbyname independent of registry
        // order. Build the index once, without a freestanding heap. A
        // hash match still requires an exact byte-for-byte name match.
        private struct NameIndex: Sendable {
            private var slots = InlineArray<1024, UInt16>(repeating: 0)

            private static func hash(_ text: Span<UInt8>) -> Int {
                var value: UInt32 = 2166136261
                for i in 0..<text.count { value = (value ^ UInt32(text[i])) &* 16777619 }
                return Int(value)
            }

            init() {
                // Keep spare buckets even if the catalog outgrows the
                // index. Remaining entries use the same exact comparison.
                let mask = slots.count - 1
                for i in 0..<min(Key.count, slots.count / 2) {
                    guard let key = Key(rawValue: i) else { break }
                    var bucket = key.withInfo { _, name, _ in Self.hash(name.utf8Span.span) } & mask
                    while slots[bucket] != 0 { bucket = (bucket + 1) & mask }
                    slots[bucket] = UInt16(i + 1)
                }
            }

            func find(_ text: Span<UInt8>) -> Key? {
                let mask = slots.count - 1
                var bucket = Self.hash(text) & mask
                while slots[bucket] != 0 {
                    if let key = Key(rawValue: Int(slots[bucket]) - 1),
                       key.withInfo({ _, name, _ in text.equals(name) }) { return key }
                    bucket = (bucket + 1) & mask
                }
                var i = slots.count / 2
                while i < Key.count {
                    if let key = Key(rawValue: i), key.withInfo({ _, name, _ in text.equals(name) }) { return key }
                    i += 1
                }
                return nil
            }
        }

        private static let names = NameIndex()

        static func named(_ name: Span<UInt8>) -> Key? {
            // FreeBSD accepts one trailing dot on a subtree name.
            let length = name.count > 0 && name[name.count - 1] == 46 ? name.count - 1 : name.count
            return names.find(name.extracting(0..<length))
        }

        func withFormat<T>(_ body: (UInt8, String) -> T) -> T {
            if directory { return body(1, "N") }
            return switch self {
            #if MAC_BIBA
            case .biba: body(1, "N")
            case .bibaEnabled: body(2, "I")
            #endif
            case .osRevision, .posixVersion, .jobControl, .savedIDs, .iovMax, .hz,
                 .stackProt, .maxThreads: body(2, "I")
            case .psStrings, .userStack, .maxStackSize, .userMem: body(8, "LU")
            case .model, .counterChoice: body(3, "A")
            case .counterHz: body(9, "QU")
            case .counterMask, .counterNow: body(6, "IU")
            case .counterQuality, .wallClockLocal, .timeZoneAdjustment: body(2, "I")
            case .busInfo: body(5, "S,u_businfo")
            case .busDevices, .busRman: body(1, "N")
            case .pageSizes: body(5, "S,pagesizes")
            #if arch(x86_64)
            case .floatingPoint, .cpuMHz: body(2, "I")
            case .tscFrequency: body(9, "QU")
            #endif
            case .mac, .ifoff, .swapInfo: body(1, "N")
            case .firstSwap: body(5, "S,xswdev")
            case .cpuTime, .cpuTimes: body(7, "LU")
            case .ccpu, .total: body(6, "IU")
            case .active, .inactive, .laundry, .wired, .free: body(15, "IU")
            case .faults, .forks, .vforks, .rforks, .forkPages,
                 .vforkPages, .rforkPages, .swapIn, .swapOut, .switches,
                 .syscalls, .traps, .interrupts, .swapPagesIn, .swapPagesOut: body(9, "QU")
            case .bufspace: body(7, "L")
            case .swapMax: body(8, "LU")
            case .clockrate: body(5, "S,clockinfo")
            case .procAll: body(5, "S,proc")
            case .procPid, .procPgrp, .procSid, .procTty, .procUid, .procRuid,
                 .procProc, .procRgid, .procGid, .procPathname, .procPidTd, .procPgrpTd,
                 .procSidTd, .procTtyTd, .procUidTd, .procRuidTd, .procProcTd, .procRgidTd,
                 .procGidTd, .procFiledesc, .procCwd, .procGroups, .procVector,
                 .procStrings, .procUmask, .procNfds: body(1, "N")
            case .vmTotal: body(5, "S,vmtotal")
            case .loadavg: body(5, "S,loadavg")
            case .swapCount, .dmmax, .lastPID, .fscale: body(2, "I")
            case .ifoffEnabled, .ifoffLoop, .ifoffOther, .ifoffBPF: body(2, "I")
            case .cpuSetMinimum, .macVersion: body(6, "IU")
            case .macLabeled, .swapTotal: body(9, "QU")
            case .availPages: body(7, "L")
            case .physMem, .realMem, .maxUserWired, .localSendSpace, .localReceiveSpace: body(8, "LU")
            case .random, .devname, .bootID: body(5, "")
            case .hostID: body(8, "LU")
            case .racct: body(10, "CU")
            case .somaxconn, .soacceptqueue: body(6, "IU")
            case .semmni, .semmns, .semmnu, .semmsl, .semopm, .semume, .semvmx, .semaem,
                 .seeUIDs, .seeGIDs, .seeJails, .posixShm: body(2, "I")
            case .openFiles, .domains, .userMount, .sysVShm, .sysVSem, .sysVMsg: body(2, "I")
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
            case .capMode, .capRights, .exterrStrings, .cpuSetSize, .devctlQueue, .jailed, .jailVnet, .secureLevel, .ncpu, .pagesize,
                 .smpMaxID, .smpMaxCPUs, .smpOverlap, .smpActive, .smpCPUs, .smpThreads, .smpCores,
                 .mapAtZero, .pidMax, .osreldate, .maxProc, .maxFiles,
                 .msgmni, .msgmnb, .msgtql, .msgmax, .msgssz, .msgseg,
                 .inotifyEvents, .argMax, .groups, .maxFD, .maxUserProc, .byteOrder: body(2, "I")
            case .smpFastCalls: body(5, "S,swiftbsd_smp_fastcalls")
            case .smpDispatch: body(5, "S,swiftbsd_smp_dispatch")
            case .rtAsynchronousIo, .rtMappedFiles, .rtMemlock, .rtMemlockRange,
                 .rtMemoryProtection, .rtMessagePassing, .rtPrioritizedIo, .rtPriorityScheduling,
                 .rtRealtimeSignals, .rtSemaphores, .rtFsync, .rtSharedMemoryObjects,
                 .rtSynchronizedIo, .rtTimers, .rtAioListioMax, .rtAioMax,
                 .rtAioPrioDeltaMax, .rtDelaytimerMax, .rtMqOpenMax, .rtPagesize,
                 .rtRtsigMax, .rtSemNsemsMax, .rtSemValueMax, .rtSigqueueMax,
                 .rtTimerMax: body(2, "I")
            case .userCsPath, .schedName, .counterName, .supportedArch: body(3, "A")
            case .userBcBaseMax, .userBcDimMax, .userBcScaleMax, .userBcStringMax: body(2, "I")
            case .userCollWeightsMax, .userExprNestMax, .userLineMax, .userReDupMax: body(2, "I")
            case .userPosix2Version, .userPosix2CBind, .userPosix2CDev, .userPosix2CharTerm: body(2, "I")
            case .userPosix2FortDev, .userPosix2FortRun, .userPosix2Localedef, .userPosix2SwDev: body(2, "I")
            case .userPosix2Upe, .userStreamMax, .userTznameMax, .threadLimit: body(2, "I")
            case .swapReserved: body(9, "QU")
            case .pageBytes, .pageCache: body(6, "IU")
            case .shmMax, .shmMin, .shmCount, .shmAttachments: body(8, "LU")
            case .shmAll, .maxSockbuf, .userWire: body(8, "LU")
            default: body(3, "A")
            }
        }
    }

    // Only the whole-table requests need a scheduler snapshot by name.
    // Other KERN_PROC handlers take a fourth component via __sysctl.
    static func namedProcessTable(_ r: UserFrame) -> UInt64? {
        guard r.x8 == 570, r.x1 >= 13, r.x1 <= 18 else { return nil }
        return UserSpace.read(r.x0, r.x1) { name -> UInt64? in
            let n = name.count - (name[name.count - 1] == 46 ? 1 : 0)
            let text = name.extracting(0..<n)
            if text.equals("kern.proc.all") { return 0 }
            if text.equals("kern.proc.proc") { return 8 }
            if text.equals("kern.proc.proc_td") { return 24 }
            return nil
        } ?? nil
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
                if prefix & 0xffff_ffff == 0 {
                    let op = prefix >> 32
                    let suffix = mib.extracting(8..<mib.count)
                    switch op {
                    case 1, 4, 5: // NAME, OIDFMT, OIDDESCR
                        query = op
                        return Key.indexed(suffix)
                    case 2, 7: // NEXT, NEXTNOSKIP
                        query = op
                        return Key.indexed(suffix, next: true, nodes: op == 7)
                    case 3: break
                    default: return nil // no aggregation labels registered
                    }
                }
                translate = count == 2 && prefix == 3 << 32 // CTL_SYSCTL_NAME2OID
                // libdevinfo appends the generation and record indices.
                // Only handler nodes accept these extra MIB components.
                if count > 3, prefix == (0x401 << 32 | 6),
                   let bus = Key.indexed(mib.extracting(0..<12)),
                   bus == .busDevices || bus == .busRman { return bus }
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
        if !key.available { return .error(2) }
        if !translate && r.x4 != 0 {
            guard query == 0 else { return .error(1) }
            #if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
            let displayQueue = key == .devctlQueue && KMS.available
            #else
            let displayQueue = false
            #endif
            if displayQueue || key.ifoffSetting || key == .maxUserWired || key == .hostID ||
               key == .domainname || key == .hostUUID {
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
        // FreeBSD vm_meter.c retains 32-bit reads for old consumers.
        func event(_ value: UInt64) -> ResultCode {
            number(value, r.x2 != 0 && space == 4 ? 4 : 8)
        }
        func string(_ text: String) -> ResultCode {
            let value = text.utf8Span.span
            return reply(UInt64(value.count + 1)) { bytes in
                for i in 0..<bytes.count { bytes[i] = i == value.count ? 0 : value[i] }
            }
        }
        if translate || query == 2 || query == 7 {
            let path = key.withInfo { path, _, _ in path }
            let depth = Key.depth(path)
            return reply(UInt64(depth * 4)) { bytes in
                for i in 0..<bytes.count {
                    let component = (path >> (12 * (depth - 1 - i / 4))) & 0xfff
                    bytes[i] = UInt8(truncatingIfNeeded: component >> (8 * (i % 4)))
                }
            }
        }
        if query == 1 { return key.withInfo { _, name, _ in string(name) } }
        if query == 5 { return key.withInfo { _, _, description in string(description) } }
        if query == 4 {
            return key.withFormat { kind, format in
                let name = format.utf8Span.span
                return reply(UInt64(5 + name.count)) { bytes in
                    bytes.update(repeating: 0)
                    if !bytes.isEmpty { bytes[0] = kind }
                    if bytes.count >= 4 {
                        switch key {
                        case .procNfds:
                            bytes[1] = 0x80
                            bytes[2] = 4
                            bytes[3] = 0x80
                        case .hostID, .domainname, .hostUUID, .bootID:
                            bytes[1] = 0x80
                            bytes[2] = 4
                            bytes[3] = key == .bootID ? 0x80 : 0xc4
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
        case .nodeKern, .nodeProc, .nodeKernSwiftBSD: return .error(21)
        // The scheduler handles process table reads and PID arguments.
        // A handler reached here lacks its required numeric selector.
        case .procAll, .procPid, .procPgrp, .procSid, .procTty, .procUid,
             .procRuid, .procProc, .procRgid, .procGid, .procPathname, .procPidTd,
             .procPgrpTd, .procSidTd, .procTtyTd, .procUidTd, .procRuidTd, .procProcTd,
             .procRgidTd, .procGidTd, .procFiledesc, .procCwd, .procGroups,
             .procVector, .procStrings, .procUmask, .procNfds: return .error(22)
        case .nodeKernIpc: return .error(21)
        case .nodeKernFeatures: return .error(21)
        case .nodeKernRacct: return .error(21)
        case .nodeKernSched: return .error(21)
        #if FFCLOCK
        case .nodeKernSysclock: return .error(21)
        case .nodeKernSysclockFfclock: return .error(21)
        #endif
        case .nodeKernSmp: return .error(21)
        case .nodeKernThreads: return .error(21)
        case .nodeKernTimecounter, .nodeCounters, .nodeClock, .nodeMachdep: return .error(21)
        case .nodeVm: return .error(21)
        case .nodeVmStats: return .error(21)
        case .nodeVmStatsVm, .nodeVmStatsSys: return .error(21)
        case .nodeVfs: return .error(21)
        case .nodeVfsInotify: return .error(21)
        case .nodeNet: return .error(21)
        case .nodeNetLocal: return .error(21)
        case .nodeNetLocalStream: return .error(21)
        #if NETWORK
        case .nodeNetInet: return .error(21)
        case .nodeNetInetIp: return .error(21)
        case .nodeNetInetIpPortrange: return .error(21)
        case .nodeNetInetIcmp: return .error(21)
        case .nodeNetInetTcp: return .error(21)
        case .nodeNetInetUdp: return .error(21)
        case .nodeNetLink: return .error(21)
        case .nodeNetLinkEther: return .error(21)
        case .nodeNetLinkEtherInet: return .error(21)
        #endif
        case .nodeHw: return .error(21)
        case .nodeHwBus: return .error(21)
        case .busInfo: return number(BusDevices.info, 8)
        case .busDevices, .busRman:
            return BusDevices.query(r, resources: key == .busRman, reply: reply)
        case .nodeUser, .nodePosix: return .error(21)
        // Match the FreeBSD POSIX option registry. Options without a
        // registered version read zero even when libc supplies a constant.
        case .rtAsynchronousIo, .rtMappedFiles, .rtMessagePassing, .rtPriorityScheduling,
             .rtRealtimeSignals, .rtSemaphores, .rtFsync, .rtSharedMemoryObjects,
             .rtTimers: return number(200112)
        case .rtMemlock, .rtMemlockRange, .rtMemoryProtection, .rtPrioritizedIo,
             .rtSynchronizedIo, .rtAioPrioDeltaMax: return number(0)
        case .rtAioListioMax, .rtAioMax: return number(RealtimeCapacity.aio)
        case .rtDelaytimerMax, .rtSemValueMax: return number(UInt64(Int32.max))
        case .rtMqOpenMax: return number(UInt64(DescriptorCapacity.perProcess))
        case .rtPagesize: return number(4096)
        case .rtRtsigMax: return number(62)
        case .rtSemNsemsMax: return number(RealtimeCapacity.semaphores)
        case .rtSigqueueMax: return number(RealtimeCapacity.queuedSignals)
        case .rtTimerMax: return number(RealtimeCapacity.timers)
        case .nodeSecurity: return .error(21)
        case .nodeSecurityJail: return .error(21)
        case .nodeSecurityJailParam: return .error(21)
        case .nodeSecurityJailParamHost: return .error(21)
        case .nodeSecurityJailParamChildren: return .error(21)
        case .nodeSecurityJailParamIp4: return .error(21)
        case .nodeSecurityJailParamIp6: return .error(21)
        case .nodeSecurityBsd: return .error(21)
        case .userCsPath: return string("/usr/bin:/bin:/usr/sbin:/sbin")
        case .userBcBaseMax: return number(99)
        case .userBcDimMax: return number(2048)
        case .userBcScaleMax: return number(99)
        case .userBcStringMax: return number(1000)
        case .userCollWeightsMax: return number(10)
        case .userExprNestMax: return number(32)
        case .userLineMax: return number(2048)
        case .userReDupMax: return number(255)
        case .userPosix2Version: return number(199212)
        case .userPosix2CBind: return number(0)
        case .userPosix2CDev: return number(0)
        case .userPosix2CharTerm: return number(0)
        case .userPosix2FortDev: return number(0)
        case .userPosix2FortRun: return number(0)
        case .userPosix2Localedef: return number(0)
        case .userPosix2SwDev: return number(0)
        case .userPosix2Upe: return number(0)
        case .userStreamMax: return number(20)
        case .userTznameMax: return number(255)
        case .shmMax: return number(FrameAllocator.sharedLimit, 8)
        case .shmMin: return number(1, 8)
        case .shmCount: return number(SharedMemoryCapacity.segments, 8)
        case .shmAttachments: return number(SharedMemoryCapacity.attachments, 8)
        case .shmAll: return number(min(UInt64(FrameAllocator.capacity), FrameAllocator.sharedLimit / 4096 * SharedMemoryCapacity.segments), 8)
        case .maxSockbuf: return number(DescriptorCapacity.socketBuffer, 8)
        case .schedName, .schedAvailable: return string("SwiftBSD")
        case .sysVShm, .sysVSem, .sysVMsg, .domains: return number(1)
        case .userMount: return number(0)
        case .bootfile:
            #if NATIVE_DISK
            return string("/boot/loader.efi")
            #else
            return string("")
            #endif
        case .openFiles:
            #if hasFeature(Embedded)
            return number(Filesystem.systemOpenFiles)
            #else
            return number(0)
            #endif
        case .disks:
            #if NATIVE_DISK && !XFCE
            if NativeFiles.active {
                switch VirtioBlock.transport {
                case .virtio: return string("vtbd0")
                case .ahci: return string("ada0")
                case .nvme: return string("nda0")
                }
            }
            #endif
            return string("")
        // Firmware clocks are read as UTC, with no local time correction.
        case .wallClockLocal, .timeZoneAdjustment: return number(0)
        case .counterHz: return number(frequency, 8)
        case .counterMask: return number(0xffff_ffff)
        case .counterNow: return number(clock_ticks())
        case .threadLimit: return number(UInt64(PeerSlots<UInt8>(repeating: 0).count + 1))
        #if arch(x86_64)
        case .tscFrequency: return number(frequency, 8)
        case .cpuMHz: return number((frequency + 5_000) / 1_000_000)
        case .counterChoice: return string("TSC(800)")
        case .counterQuality: return number(800)
        case .counterName: return string("TSC")
        case .supportedArch: return string("amd64")
        #else
        case .counterChoice: return string("ARM MPCore Timecounter(1000)")
        case .counterQuality: return number(1000)
        case .counterName: return string("ARM MPCore Timecounter")
        case .supportedArch: return string("arm64")
        #endif
        case .pageBytes: return number(4096)
        case .pageCache: return number(0)
        case .userWire: return number(r.x2 == 0 ? 0 : TopMemory.userWired, 8)
        case .vmTotal: return reply(88) { TopMemory.writeTotal(&$0) }
        case .swapReserved:
            #if hasFeature(Embedded)
            return number(r.x2 == 0 ? 0 : UserSpace.reservedBytes, 8)
            #else
            return number(UInt64(SwapDevice.used) * 4096, 8)
            #endif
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
        case .faults: return event(TopMemory.faults)
        case .forks: return event(TopMemory.forks)
        case .vforks: return event(TopMemory.vforks)
        case .rforks: return event(TopMemory.rforks)
        case .forkPages: return event(TopMemory.forkPages)
        case .vforkPages: return event(TopMemory.vforkPages)
        case .rforkPages: return event(TopMemory.rforkPages)
        case .switches: return event(TopMemory.switches)
        case .syscalls: return event(TopMemory.syscalls)
        case .traps: return event(TopMemory.traps)
        case .interrupts: return event(TopMemory.interrupts)
        // SwapDevice transfers exactly one page per operation.
        case .swapPagesIn, .swapIn: return event(TopMemory.swapPagesIn)
        case .swapPagesOut, .swapOut: return event(TopMemory.swapPagesOut)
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
        case .osRevision: return number(199506) // BSD, sys/param.h
        case .posixVersion: return number(200809) // _POSIX_VERSION
        case .jobControl: return number(1)
        // FreeBSD sys/unistd.h deliberately leaves _POSIX_SAVED_IDS
        // undefined despite supporting seteuid and setegid.
        case .savedIDs: return number(0)
        case .iovMax: return number(1024) // readv/writev, Filesystem.swift
        case .hz: return number(100) // kern.clockrate.hz
        case .stackProt: return number(3) // PROT_READ | PROT_WRITE
        case .maxThreads:
            return number(ProcessCapacity.count + UInt64(PeerSlots<UInt8>(repeating: 0).count))
        case .maxStackSize:
            #if hasFeature(Embedded)
            return number(ProcessResources.maximumStack, 8)
            #else
            return number(8 << 20, 8)
            #endif
        case .psStrings, .userStack:
            // Match AT_USRSTACKBASE and AT_PS_STRINGS in InitialStack.
            return number(0x0800_0000 - (key == .psStrings ? 32 : 0), 8)
        case .userMem:
            return number(UInt64(TopMemory.total - TopMemory.wired) * 4096, 8)
        case .pageSizes:
            // FreeBSD returns MAXPAGESIZES size_t slots, truncating the
            // request to the caller's buffer. Only 4 KiB pages are exposed.
            #if arch(x86_64)
            let length: UInt64 = 3 * 8
            #else
            let length: UInt64 = 4 * 8
            #endif
            return reply(r.x2 == 0 ? length : min(length, space)) { bytes in
                for i in 0..<bytes.count { bytes[i] = i == 1 ? 16 : 0 }
            }
        #if arch(x86_64)
        case .floatingPoint: return number(1) // x87 and SSE enabled by entry.S
        #endif
        case .model:
            #if arch(x86_64)
            #if hasFeature(Embedded)
            if cpu_extended_leaf(0x8000_0000).a >= 0x8000_0004 {
                // The three extended brand leaves hold up to 48 ASCII
                // bytes. Trim the padding used by older Intel processors.
                var brand = InlineArray<49, UInt8>(repeating: 0)
                var count = 0
                leaves: for n in 0..<3 {
                    let leaf = cpu_extended_leaf(0x8000_0002 + UInt32(n))
                    let words: InlineArray<4, UInt32> = [leaf.a, leaf.b, leaf.c, leaf.d]
                    for i in 0..<16 {
                        let byte = UInt8(truncatingIfNeeded: words[i / 4] >> (8 * (i % 4)))
                        if byte < 32 || byte > 126 { break leaves }
                        if byte == 32 && count == 0 { continue }
                        brand[count] = byte
                        count += 1
                    }
                }
                while count > 0 && brand[count - 1] == 32 { count -= 1 }
                if count > 0 {
                    brand[count] = 0
                    return reply(UInt64(count + 1)) { data in
                        for i in 0..<data.count { data[i] = brand[i] }
                    }
                }
            }
            #endif
            return string("x86-64")
            #elseif hasFeature(Embedded)
            // HVF masks the part number on some Apple CPUs. Expose the
            // identifier reported to the guest without guessing a model.
            let midr = cpu_midr()
            let prefix = "Apple ARM64 (midr: ".utf8Span.span
            let start = midr >> 24 == 0x61 ? 0 : 6
            return reply(UInt64(prefix.count - start + 10)) { data in
                for i in 0..<data.count {
                    let position = start + i - prefix.count
                    if position < 0 { data[i] = prefix[start + i] }
                    else if position < 8 {
                        let digit = UInt8((midr >> ((7 - position) * 4)) & 15)
                        data[i] = digit < 10 ? digit + 48 : digit + 87
                    } else { data[i] = position == 8 ? 41 : 0 }
                }
            }
            #else
            return string("ARM64")
            #endif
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
            return number(1, 1)
            #else
            return number(0, 1)
            #endif
        case .mapAtZero: return number(0) // User mappings always exclude page zero.
        case .jailed: return number(jailHost.isEmpty ? 0 : 1)
        case .jailName, .jailHostname: return string("256")
        case .jailPath: return string("1024")
        case .jailIPv4: return number(4, 8)
        case .jailIPv6: return number(16, 8)
        case .jailID, .jailParent, .jailChildren, .jailChildLimit, .jailPersist, .jailDying:
            return number(0)
        case .jailVnet: return number(0)
        case .devctlQueue:
            #if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
            if KMS.available && r.x4 != 0 {
                guard r.x5 == 4 else { return .error(22) }
                guard let value = UserSpace.read(r.x4, 4, { $0[1] | $0[2] | $0[3] == 0 ? $0[0] : 255 })
                else { return .error(14) }
                guard value <= 1 else { return .error(22) }
                let result = number(DisplayEvents.capacity)
                if case .value = result { DisplayEvents.configure(value != 0) }
                return result
            }
            return number(DisplayEvents.capacity)
            #else
            return number(0)
            #endif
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
        case .seeUIDs, .seeGIDs, .seeJails, .posixShm: return number(1)
        case .somaxconn, .soacceptqueue: return number(DescriptorCapacity.backlog)
        case .semmni: return number(SemaphoreCapacity.sets)
        case .semmns, .semmsl: return number(SemaphoreCapacity.cells)
        case .semmnu: return number(ProcessCapacity.count)
        case .semopm: return number(SemaphoreCapacity.operations)
        case .semume: return number(SemaphoreCapacity.undo)
        case .semvmx: return number(UInt64(SemaphoreCapacity.maximum))
        case .semaem: return number(UInt64(SemaphoreCapacity.adjustment))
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
        case .hostID, .hostUUID, .domainname, .bootID:
            return hostInfo(key, r, jailed: !jailHost.isEmpty, reply: reply)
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
        case .smpOverlap:
            #if hasFeature(Embedded)
            return number(SMP.observedOverlap)
            #else
            return number(0)
            #endif
        case .smpFastCalls, .smpDispatch:
            #if hasFeature(Embedded)
            let cpus = Int(SMP.userCount)
            #else
            let cpus = 1
            #endif
            let width = key == .smpDispatch ? 640 : 1
            return reply(UInt64(cpus * width * 8)) { bytes in
                for i in 0..<bytes.count {
                    let word = i / 8
                    let value = unsafe width == 1 ? TopMemory.events.smpFastCalls[word] :
                        TopMemory.events.dispatched[word / width][word % width]
                    bytes[i] = UInt8(truncatingIfNeeded: value >> (8 * (i % 8)))
                }
            }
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

// FreeBSD kern_mib.c keeps host identity in the prison and one random
// boot ID for the whole kernel. A jail with its own hostname starts with
// the default identity. Jails.sysctl disallows writes in that profile.
extension SystemInfo {
    private typealias HostReply = (UInt64, (inout MutableSpan<UInt8>) -> Void) -> ResultCode

    private struct HostIdentity: Sendable {
        var id = InlineArray<8, UInt8>(repeating: 0)
        var domain = InlineArray<256, UInt8>(repeating: 0)
        var uuid = InlineArray<64, UInt8>(repeating: 0)
        var boot = InlineArray<16, UInt8>(repeating: 0)
        var seeded = false

        init() {
            let initial = "00000000-0000-0000-0000-000000000000".utf8Span.span
            for i in 0..<initial.count { uuid[i] = initial[i] }
        }

        // Copy out the old value first. A short destination or failed
        // copyin must leave the stored value unchanged.
        private static func exchange(_ field: inout MutableSpan<UInt8>, _ r: UserFrame,
                                     text: Bool, reply: HostReply) -> ResultCode {
            var size = field.count
            if text {
                size = 1
                while size < field.count && field[size - 1] != 0 { size += 1 }
            }
            let result = reply(UInt64(size)) { output in
                for i in 0..<output.count { output[i] = field[i] }
            }
            guard case .value = result, r.x4 != 0 else { return result }
            let limit = UInt64(field.count)
            if text ? r.x5 >= limit : r.x5 < limit { return .error(22) }
            let count = text ? r.x5 : limit
            if count != 0 {
                guard UserSpace.read(r.x4, count, { input in
                    for i in 0..<input.count { field[i] = input[i] }
                    return true
                }) == true else { return .error(14) }
            }
            if text { field[Int(count)] = 0 }
            return result
        }

        mutating func call(_ key: Key, _ r: UserFrame, reply: HostReply) -> ResultCode {
            switch key {
            case .hostID:
                var field = id.mutableSpan
                return Self.exchange(&field, r, text: false, reply: reply)
            case .domainname:
                var field = domain.mutableSpan
                return Self.exchange(&field, r, text: true, reply: reply)
            case .hostUUID:
                var field = uuid.mutableSpan
                return Self.exchange(&field, r, text: true, reply: reply)
            case .bootID:
                guard r.x4 == 0 else { return .error(1) }
                if !seeded {
                    var bytes = boot.mutableSpan
                    guard SystemInfo.random(&bytes) else { return .error(6) } // ENXIO
                    seeded = true
                }
                return reply(16) { output in
                    for i in 0..<output.count { output[i] = boot[i] }
                }
            default: return .error(2)
            }
        }
    }

    #if hasFeature(Embedded)
    // The boot CPU handles sysctl after joining all guest workers.
    private nonisolated(unsafe) static var identity = HostIdentity()
    #else
    private static let identity = Mutex(HostIdentity())
    #endif

    private static func hostInfo(_ key: Key, _ r: UserFrame, jailed: Bool, reply: HostReply) -> ResultCode {
        if jailed && key != .bootID {
            guard r.x4 == 0 else { return .error(1) }
            var local = HostIdentity()
            return local.call(key, r, reply: reply)
        }
        #if hasFeature(Embedded)
        return unsafe identity.call(key, r, reply: reply)
        #else
        return identity.withLock { $0.call(key, r, reply: reply) }
        #endif
    }
}
