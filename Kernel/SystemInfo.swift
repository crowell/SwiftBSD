// FreeBSD LP64 sysctls and timekeeping for the single-CPU kernel.
struct SystemInfo {
    private struct Clock {
        let frequency = clock_frequency()
        let epoch = readRTC()
        let ticks = clock_ticks()
    }
    private static let clock = Clock()
    static func start() { _ = clock }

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

    private static func readRTC() -> UInt64? {
        #if arch(x86_64)
        for _ in 0..<4096 {
            let sample = clock_rtc()
            if sample != 0 && sample == clock_rtc() { return unixSeconds(sample) }
        }
        return nil
        #else
        return clock_rtc()
        #endif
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
                let ticks = now - clock.ticks
                seconds = ticks / hz
                if wall {
                    guard let epoch = clock.epoch else { return .error(5) }
                    seconds += epoch
                }
                if id != 13 { fraction = (ticks % hz) * (timeval ? 1_000_000 : 1_000_000_000) / hz }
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

    // Convert relative durations or absolute times to a hardware deadline.
    // Round up to a whole tick so a short interval cannot end prematurely.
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
        var interval = seconds
        if flags == 1 && wall {
            guard let epoch = clock.epoch else { return 5 }
            if seconds < epoch { return 0 }
            interval -= epoch
        }
        let base = flags == 1 ? clock.ticks : now
        let fraction = (nanos * hz + 999_999_999) / 1_000_000_000
        guard fraction <= UInt64.max - base,
              interval <= (UInt64.max - base - fraction) / hz else { return 22 }
        let deadline = base + interval * hz + fraction
        if deadline <= now { return 0 }
        return wait(deadline) == 0 ? 45 : 0
    }

    // A two-component MIB packed as group << 16 | leaf. The final three
    // KERN leaves are local dynamic IDs for sysctlbyname(3).
    private enum Key: UInt64 {
        case ostype = 0x10001, release = 0x10002, version = 0x10004, hostname = 0x1000a
        case boottime = 0x10015, osreldate = 0x10018, ident = 0x10400, build = 0x10401
        case pidMax = 0x10402, devname = 0x10403
        case machine = 0x60001, ncpu = 0x60003, pagesize = 0x60007, arch = 0x6000b

        static func named(_ name: Span<UInt8>) -> Key? {
            if name.equals("kern.ostype") { return .ostype }
            if name.equals("kern.osrelease") { return .release }
            if name.equals("kern.version") { return .version }
            if name.equals("kern.hostname") { return .hostname }
            if name.equals("kern.boottime") { return .boottime }
            if name.equals("kern.osreldate") { return .osreldate }
            if name.equals("kern.ident") { return .ident }
            if name.equals("kern.build_id") { return .build }
            if name.equals("kern.devname") { return .devname }
            if name.equals("kern.pid_max") { return .pidMax }
            if name.equals("hw.machine") { return .machine }
            if name.equals("hw.ncpu") { return .ncpu }
            if name.equals("hw.pagesize") { return .pagesize }
            if name.equals("hw.machine_arch") { return .arch }
            return nil
        }
    }

    private static func sysctl(_ r: UserFrame) -> ResultCode {
        var key: Key?
        var translate = false
        if r.x8 == 202 {
            let count = r.x1 & 0xffff_ffff
            guard count >= 2, count <= 24 else { return .error(22) }
            guard let mib = UserSpace.read(r.x0, count * 4, { $0.littleWord(at: 0) })
            else { return .error(14) }
            guard count == 2, mib & 0xffff0000ffff0000 == 0 else { return .error(2) }
            translate = mib == 3 << 32 // CTL_SYSCTL, CTL_SYSCTL_NAME2OID
            key = Key(rawValue: (mib & 0xffff) << 16 | (mib >> 32))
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
        guard translate || key == .devname || r.x4 == 0 else { return .error(1) }

        // Honor size queries and return a partial result with ENOMEM when
        // the caller's output buffer is short. No user pointers escape.
        var space: UInt64 = 0
        if r.x3 != 0 {
            guard let size = UserSpace.read(r.x3, 8, { $0.littleWord(at: 0) })
            else { return .error(14) }
            space = size
        }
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
        if translate { return number((key.rawValue >> 16) | (key.rawValue & 0xffff) << 32, 8) }
        switch key {
        case .ostype: return string("FreeBSD")
        case .release: return string("15.2-RELEASE")
        case .version: return string("FreeBSD 15.2-RELEASE (SwiftBSD kernel)")
        case .hostname: return string("swiftbsd")
        case .ident: return string("SwiftBSD")
        case .build: return string("SwiftBSD-15.2")
        case .devname:
            guard r.x5 == 8 else { return .error(22) }
            guard let device = UserSpace.read(r.x4, 8, { $0.littleWord(at: 0) }) else { return .error(14) }
            guard device == 34 else { return .error(2) }
            return string("console")
        case .pidMax: return number(UserSpace.pidMax)
        case .osreldate: return number(1502000)
        case .boottime:
            guard let epoch = clock.epoch else { return .error(5) }
            return number(epoch, 16) // timeval with zero microseconds
        case .ncpu: return number(1)
        case .pagesize: return number(4096)
        #if arch(x86_64)
        case .machine, .arch: return string("amd64")
        #else
        case .machine: return string("arm64")
        case .arch: return string("aarch64")
        #endif
        }
    }

    static func call(_ r: UserFrame) -> ResultCode? {
        switch r.x8 {
        case 116, 232, 234: return time(r)
        case 122, 233: return .error(1) // settimeofday, clock_settime
        case 202, 570: return sysctl(r)
        case 240, 244:
            let error = sleepError(r)
            // clock_nanosleep returns its POSIX error as a normal result.
            return error == 0 || r.x8 == 244 ? .value(error) : .error(error)
        default: return nil
        }
    }
}
