// FreeBSD LP64 sysctls and timekeeping for the single-CPU kernel.
struct SystemInfo {
    private struct Clock {
        let frequency = clock_frequency()
        let epoch = readRTC()
        let ticks = clock_ticks()
    }
    private static let clock = Clock()
    static func start() { _ = clock }
    static var frequency: UInt64 { clock.frequency }
    static var bootEpoch: UInt64? { clock.epoch }
    static var monotonicTicks: UInt64 { clock_ticks() &- clock.ticks }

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

    // Pack each supported MIB component into 16 bits, most significant
    // component first. OID_AUTO identifiers are local to this kernel.
    private enum Key: UInt64 {
        case ostype = 0x10001, release = 0x10002, version = 0x10004, hostname = 0x1000a
        case boottime = 0x10015, osreldate = 0x10018, ident = 0x10400, build = 0x10401
        case maxProc = 0x10006, maxFiles = 0x10007, argMax = 0x10008, groups = 0x10012
        case maxFD = 0x1001b, maxUserProc = 0x1001c, byteOrder = 0x60004
        case random = 0x10025, pidMax = 0x10402, devname = 0x10403, console = 0x10404, secureLevel = 0x10009
        case availPages = 0x60400, rootMountHold = 0x30400, localBase = 0x80015
        case devctlQueue = 0x0006_0401_0400
        #if NETWORK
        case inet = 0x0001_0405_0400
        #endif
        case jailed = 0x0400_0400_0400, jailVnet = 0x0400_0400_0401
        case machine = 0x60001, ncpu = 0x60003, pagesize = 0x60007, arch = 0x6000b

        static func indexed(_ mib: Span<UInt8>) -> Key? {
            guard mib.count == 8 || mib.count == 12 else { return nil }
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
            case .devname: body("kern.devname")
            case .pidMax: body("kern.pid_max")
            case .machine: body("hw.machine")
            case .ncpu: body("hw.ncpu")
            case .availPages: body("hw.availpages")
            case .devctlQueue: body("hw.bus.devctl_queue")
            #if NETWORK
            case .inet: body("kern.features.inet")
            #endif
            case .jailed: body("security.jail.jailed")
            case .jailVnet: body("security.jail.vnet")
            case .rootMountHold: body("vfs.root_mount_hold")
            case .localBase: body("user.localbase")
            case .pagesize: body("hw.pagesize")
            case .arch: body("hw.machine_arch")
            case .maxProc: body("kern.maxproc")
            case .maxFiles: body("kern.maxfiles")
            case .argMax: body("kern.argmax")
            case .groups: body("kern.ngroups")
            case .maxFD: body("kern.maxfilesperproc")
            case .maxUserProc: body("kern.maxprocperuid")
            case .byteOrder: body("hw.byteorder")
            }
        }

        static func named(_ name: Span<UInt8>) -> Key? {
            #if NETWORK
            if Key.inet.withName({ name.equals($0) }) { return .inet }
            #endif
            if Key.devctlQueue.withName({ name.equals($0) }) { return .devctlQueue }
            if Key.jailed.withName({ name.equals($0) }) { return .jailed }
            if Key.jailVnet.withName({ name.equals($0) }) { return .jailVnet }
            if Key.rootMountHold.withName({ name.equals($0) }) { return .rootMountHold }
            if Key.localBase.withName({ name.equals($0) }) { return .localBase }
            if name.equals("hw.availpages") { return .availPages }
            if name.equals("kern.arandom") { return .random }
            if name.equals("kern.console") { return .console }
            if name.equals("kern.securelevel") { return .secureLevel }
            if Key.ostype.withName({ name.equals($0) }) { return .ostype }
            if Key.release.withName({ name.equals($0) }) { return .release }
            if Key.version.withName({ name.equals($0) }) { return .version }
            if Key.hostname.withName({ name.equals($0) }) { return .hostname }
            if Key.boottime.withName({ name.equals($0) }) { return .boottime }
            if Key.osreldate.withName({ name.equals($0) }) { return .osreldate }
            if Key.ident.withName({ name.equals($0) }) { return .ident }
            if Key.build.withName({ name.equals($0) }) { return .build }
            if Key.devname.withName({ name.equals($0) }) { return .devname }
            if Key.pidMax.withName({ name.equals($0) }) { return .pidMax }
            if Key.machine.withName({ name.equals($0) }) { return .machine }
            if Key.ncpu.withName({ name.equals($0) }) { return .ncpu }
            if Key.pagesize.withName({ name.equals($0) }) { return .pagesize }
            if Key.arch.withName({ name.equals($0) }) { return .arch }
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
            case .availPages: body(7, "L")
            case .random: body(5, "")
            case .boottime: body(5, "S,timeval")
            #if NETWORK
            case .inet: body(2, "I")
            #endif
            case .devctlQueue, .jailed, .jailVnet, .secureLevel, .ncpu, .pagesize,
                 .pidMax, .osreldate, .maxProc, .maxFiles,
                 .argMax, .groups, .maxFD, .maxUserProc, .byteOrder: body(2, "I")
            default: body(3, "A")
            }
        }
    }

    private static func sysctl(_ r: UserFrame, uid: UInt64) -> ResultCode {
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
        if !translate && r.x4 != 0 {
            guard query == 0 else { return .error(1) }
            switch key {
            case .devname: break // read with device number as input
            case .devctlQueue:
                // Built-in devices have no event queue. FreeBSD's live
                // devctl handler likewise permits only disabling it.
                guard uid == 0 else { return .error(1) }
                guard r.x5 == 4 else { return .error(22) }
                guard let zero = UserSpace.read(r.x4, 4, {
                    $0[0] | $0[1] | $0[2] | $0[3] == 0
                }) else { return .error(14) }
                guard zero else { return .error(22) }
            default: return .error(1)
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
            let depth = key.rawValue > UInt32.max ? 3 : 2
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
                    if bytes.count >= 4 { bytes[3] = key == .devctlQueue ? 0xc0 : 0x80 } // RW or RD
                    for i in 0..<name.count where i + 4 < bytes.count { bytes[i + 4] = name[i] }
                }
            }
        }
        switch key {
        case .random: // KERN_ARND
            var complete = true
            let result = reply(min(space, 256)) { complete = random(&$0) }
            return complete ? result : .error(5)
        case .console: return string("ttyu0,/ttyu0,")
        case .devctlQueue, .jailed, .jailVnet: return number(0)
        #if NETWORK
        case .inet: return number(1) // libc feature_present("inet")
        #endif
        case .rootMountHold: return string("")
        case .localBase: return string("/usr/local")
        case .secureLevel: return number(0xffff_ffff) // -1, securelevels disabled
        case .maxFD: return number(19)
        case .maxProc, .maxUserProc: return number(UserSpace.pidMax)
        case .maxFiles: return number(128)
        // _SC_PHYS_PAGES is the total number of managed frames across
        // processes, independent of current use and reserved boot memory.
        case .availPages: return number(UInt64(FrameAllocator.capacity), 8)
        case .argMax: return number(15616)
        case .groups: return number(64)
        case .byteOrder: return number(1234)
        case .ostype: return string("FreeBSD")
        case .release: return string("15.2-RELEASE")
        case .version: return string("FreeBSD 15.2-RELEASE (SwiftBSD)")
        case .hostname: return string("swiftbsd")
        case .ident: return string("SwiftBSD")
        case .build: return string("SwiftBSD-15.2")
        case .devname:
            guard r.x5 == 8 else { return .error(22) }
            guard let device = UserSpace.read(r.x4, 8, { $0.littleWord(at: 0) }) else { return .error(14) }
            guard device == 34 else { return .error(2) }
            return string("ttyu0")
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

    static func call(_ r: UserFrame, uid: UInt64 = 0) -> ResultCode? {
        switch r.x8 {
        case 116, 232, 234: return time(r)
        case 122, 233: return .error(1) // settimeofday, clock_settime
        case 202, 570: return sysctl(r, uid: uid)
        case 240, 244:
            let error = sleepError(r)
            // clock_nanosleep returns its POSIX error as a normal result.
            return error == 0 || r.x8 == 244 ? .value(error) : .error(error)
        default: return nil
        }
    }
}
