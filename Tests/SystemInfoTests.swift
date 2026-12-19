import Synchronization

// Stand in for the machine counter, C register frame and checked copyin/out.
// Host tests cannot access the guest's memory or I/O ports.
struct UserFrame {
    var x0: UInt64 = 0, x1: UInt64 = 0, x2: UInt64 = 0, x3: UInt64 = 0
    var x4: UInt64 = 0, x5: UInt64 = 0, x8: UInt64 = 0
}
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }

enum Platform { static let virtual = false; static let firmwareMemory: UInt64 = 6 << 30 }

private let counter = Mutex<UInt64>(50_000)
private let canWait = Mutex(true)
func clock_ticks() -> UInt64 { counter.withLock { $0 } }
func cpu_random() -> UInt64 { 0x0807060504030201 }
func clock_frequency() -> UInt64 { 1_000_000 }
func clock_wait(_ deadline: UInt64) -> UInt64 {
    guard canWait.withLock({ $0 }) else { return 0 }
    counter.withLock { $0 = deadline }
    return 1
}
func clock_rtc() -> UInt64 {
    #if arch(x86_64)
    return 0x0220_0001_0100_0000
    #else
    return 946684800 // 2000-01-01 UTC
    #endif
}

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[offset + i]) << (i * 8) }
        return value
    }
    func equals(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard bytes.count == count else { return false }
        for i in 0..<count where self[i] != bytes[i] { return false }
        return true
    }
}

enum UserSpace {
    static let pidMax: UInt64 = 17
    private static let wireLimit = Mutex<UInt64>(512)
    static var maxUserWired: UInt64 {
        get { wireLimit.withLock { $0 } }
        set { wireLimit.withLock { $0 = newValue } }
    }
    private static let page = Mutex([UInt8](repeating: 0, count: 4096))
    static func read<T>(_ va: UInt64, _ count: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard va > 0, va < 4096, count <= 4096 - va else { return nil }
        let copy = page.withLock { $0 }
        return body(copy.span.extracting(Int(va)..<Int(va + count)))
    }
    static func write(_ va: UInt64, _ count: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard va > 0, va < 4096, count <= 4096 - va else { return false }
        page.withLock { page in
            let range = Int(va)..<Int(va + count)
            var bytes = Array(page[range])
            var span = bytes.mutableSpan
            body(&span)
            page.replaceSubrange(range, with: bytes)
        }
        return true
    }
    static func word(_ at: UInt64) -> UInt64 {
        read(at, 8) { $0.littleWord(at: 0) }!
    }
    static func put(_ at: UInt64, _ value: UInt64) {
        precondition(write(at, 8) { data in
            for i in 0..<8 { data[i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        })
    }
}

@main
struct SystemInfoTests {
    private static func startupQueries() {
        func named(_ name: String) -> UserFrame {
            let text = Array(name.utf8)
            let n = UInt64(text.count)
            precondition(UserSpace.write(256, n) { b in
                for i in text.indices { b[i] = text[i] }
            })
            UserSpace.put(64, 96)
            return UserFrame(x0: 256, x1: n, x2: 128, x3: 64, x8: 570)
        }
        // top aborts if any value has the wrong LP64 size.
        for (key, length) in [
            ("kern.ccpu", 4), ("kern.lastpid", 4), ("kern.fscale", 4),
            ("kern.cp_time", 40), ("kern.cp_times", 40), ("kern.clockrate", 20),
            ("kern.smp.maxcpus", 4), ("kern.swiftbsd.smp_overlap", 4), ("vm.loadavg", 24), ("vm.vmtotal", 88), ("vm.swap_reserved", 8), ("vfs.bufspace", 8),
            ("vm.stats.vm.v_active_count", 4), ("vm.stats.vm.v_inactive_count", 4),
            ("vm.stats.vm.v_laundry_count", 4), ("vm.stats.vm.v_wire_count", 4),
            ("vm.stats.vm.v_free_count", 4), ("vm.stats.vm.v_page_count", 4),
            ("vm.stats.vm.v_swappgsin", 8), ("vm.stats.vm.v_swappgsout", 8),
            ("vm.dmmax", 4), ("vm.swap_maxpages", 8),
            ("vm.stats.sys.v_syscall", 8), ("vm.stats.vm.v_forkpages", 8),
            ("kern.boot_id", 16), ("kern.hostid", 8), ("kern.ipc.somaxconn", 4)
        ] {
            var req = named(key)
            precondition(SystemInfo.call(req, uid: 1000) == .value(0))
            precondition(UserSpace.word(64) == UInt64(length))
            if key == "vm.loadavg" { precondition(UserSpace.word(144) == 2048) }
            if key == "kern.ccpu" { precondition(UserSpace.word(128) & 0xffff_ffff == 0) }
            req.x2 = 0
            precondition(SystemInfo.call(req) == .value(0) && UserSpace.word(64) == UInt64(length))
            req.x2 = 128
            UserSpace.put(64, UInt64(length - 1))
            precondition(SystemInfo.call(req) == .error(12) && UserSpace.word(64) == UInt64(length - 1))
        }
        for (key, selector) in [("kern.proc.all", 0), ("kern.proc.proc.", 8), ("kern.proc.proc_td", 24)] {
            precondition(SystemInfo.namedProcessTable(named(key)) == UInt64(selector))
        }
        precondition(SystemInfo.namedProcessTable(named("kern.proc.pid")) == nil)
        let legacy = named("vm.stats.sys.v_syscall")
        UserSpace.put(64, 4)
        precondition(SystemInfo.call(legacy) == .value(0) && UserSpace.word(64) == 4)

        var host = named("kern.hostid")
        host.x4 = 512
        host.x5 = 8
        UserSpace.put(512, 0x100000008)
        precondition(SystemInfo.sysctl(host, uid: 1000) == .error(1))
        host.x5 = 7
        precondition(SystemInfo.call(host) == .error(22))
        host.x5 = 8
        UserSpace.put(64, 7)
        precondition(SystemInfo.call(host) == .error(12))
        UserSpace.put(64, 8)
        precondition(SystemInfo.call(host) == .value(0) && UserSpace.word(128) == 0)
        precondition(SystemInfo.call(named("kern.hostid")) == .value(0) && UserSpace.word(128) == 0x100000008)
        let jail = Array("test".utf8)
        precondition(SystemInfo.sysctl(named("kern.hostid"), uid: 0, jailHost: jail.span) == .value(0))
        precondition(UserSpace.word(128) == 0)
        var domain = named("kern.domainname")
        domain.x4 = 512
        domain.x5 = 256
        precondition(SystemInfo.call(domain) == .error(22))
        domain.x5 = 3
        UserSpace.put(512, 0x636261)
        precondition(SystemInfo.call(domain) == .value(0))
        precondition(SystemInfo.call(named("kern.domainname")) == .value(0))
        precondition(UserSpace.word(64) == 4 && UserSpace.word(128) & 0xffff_ffff == 0x636261)
        var boot = named("kern.boot_id")
        precondition(SystemInfo.call(boot) == .value(0) && UserSpace.word(64) == 16)
        boot.x4 = 512
        boot.x5 = 16
        precondition(SystemInfo.call(boot) == .error(1))
        var wire = named("vm.max_user_wired")
        wire.x4 = 512
        wire.x5 = 8
        UserSpace.put(512, 42)
        precondition(SystemInfo.sysctl(wire, uid: 1000) == .error(1))
        precondition(SystemInfo.sysctl(wire, uid: 0) == .value(0))
        precondition(UserSpace.word(128) == 512 && UserSpace.word(64) == 8)
        wire.x5 = 4
        precondition(SystemInfo.sysctl(wire, uid: 0) == .error(22))
        precondition(SystemInfo.sysctl(named("vm.max_user_wired"), uid: 1000) == .value(0))
        precondition(UserSpace.word(128) == 42)
        for name in ["security.bsd.map_at_zero", "security.jail.jailed", "security.jail.vnet", "hw.bus.devctl_queue"] {
            let r = named(name)
            UserSpace.put(128, .max)
            precondition(SystemInfo.call(r, uid: 1001) == .value(0))
            precondition(UserSpace.word(64) == 4 && UserSpace.word(128) == 0xffff_ffff_0000_0000)
        }
        for name in ["kern.features.security_capabilities", "kern.features.security_capability_mode"] {
            UserSpace.put(128, 0)
            precondition(SystemInfo.call(named(name), uid: 1001) == .value(0))
            precondition(UserSpace.word(64) == 4 && UserSpace.word(128) == 1)
        }
        UserSpace.put(128, 0)
        precondition(SystemInfo.call(named("vfs.inotify.max_queued_events")) == .value(0))
        precondition(UserSpace.word(64) == 4 && UserSpace.word(128) == DescriptorCapacity.events)
        for (name, value) in [("kern.vm_guest", "none\0"), ("user.localbase", "/usr/local\0"), ("vfs.root_mount_hold", "\0"),
                              ("kern.version", "FreeBSD 15.2-RELEASE (SwiftBSD)\0")] {
            precondition(SystemInfo.call(named(name)) == .value(0))
            precondition(UserSpace.read(128, UserSpace.word(64)) { $0.equals(value) } == true)
        }

        #if NETWORK
        for (name, setting) in [
            ("net.inet.tcp.log_in_vain", UInt64(0)), ("net.inet.udp.log_in_vain", 0),
            ("net.inet.tcp.always_keepalive", 0), ("net.inet.tcp.rfc1323", 0),
            ("net.inet.tcp.drop_synfin", 1), ("net.inet.icmp.drop_redirect", 1),
            ("net.inet.icmp.log_redirect", 0), ("net.inet.icmp.bmcastecho", 0),
            ("net.inet.ip.sourceroute", 0), ("net.inet.ip.accept_sourceroute", 0),
            ("net.inet.ip.forwarding", 0), ("net.link.ether.inet.proxyall", 0)
        ] {
            let key = named(name)
            UserSpace.put(8, 3 << 32)
            let request = UserFrame(x0: 8, x1: 2, x2: 16, x3: 64, x4: key.x0, x5: key.x1, x8: 202)
            let depth: UInt64 = name == "net.link.ether.inet.proxyall" ? 5 : 4
            precondition(SystemInfo.call(request) == .value(0) && UserSpace.word(64) == depth * 4)
            var write = UserFrame(x0: 16, x1: depth, x2: 128, x3: 64, x4: 80, x5: 4, x8: 202)
            UserSpace.put(80, setting)
            UserSpace.put(128, 0)
            precondition(SystemInfo.call(write) == .value(0) && UserSpace.word(128) == setting)
            precondition(SystemInfo.call(write, uid: 1000) == .error(1))
            UserSpace.put(80, setting ^ 1)
            precondition(SystemInfo.call(write) == .error(22))
            write.x4 = 0
            precondition(SystemInfo.call(write) == .value(0) && UserSpace.word(128) == setting)
        }
        #endif
        // sysctl(8) resolves a name to a numeric MIB and queries its
        // format and canonical name before attempting the live write.
        let key = named("hw.bus.devctl_queue")
        UserSpace.put(8, 3 << 32)
        var r = UserFrame(x0: 8, x1: 2, x2: 16, x3: 64, x4: key.x0, x5: key.x1, x8: 202)
        UserSpace.put(64, 8)
        precondition(SystemInfo.call(r) == .error(12) && UserSpace.word(64) == 8)
        UserSpace.put(64, 12)
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(64) == 12)
        precondition(UserSpace.word(16) & 0xffff_ffff == 6)
        UserSpace.put(8, 4 << 32)
        UserSpace.put(128, 0)
        r = UserFrame(x0: 8, x1: 5, x2: 128, x3: 64, x8: 202)
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(64) == 6)
        precondition(UserSpace.word(128) == 0x49_c0000002)
        UserSpace.put(8, 1 << 32)
        UserSpace.put(64, 64)
        precondition(SystemInfo.call(r) == .value(0))
        precondition(UserSpace.read(128, UserSpace.word(64)) { $0.equals("hw.bus.devctl_queue\0") } == true)
        r = UserFrame(x0: 16, x1: 3, x4: 80, x5: 4, x8: 202)
        UserSpace.put(80, 0)
        precondition(SystemInfo.call(r, uid: 1001) == .error(1))
        precondition(SystemInfo.call(r, uid: 0) == .value(0))
        UserSpace.put(80, 1)
        precondition(SystemInfo.call(r, uid: 0) == .error(22))
        r.x5 = 3
        precondition(SystemInfo.call(r, uid: 0) == .error(22))
        r.x5 = 4
        r.x4 = 4093
        precondition(SystemInfo.call(r, uid: 0) == .error(14))
        r.x4 = 0
        UserSpace.put(16, UserSpace.word(16) | (1 << 16))
        precondition(SystemInfo.call(r) == .error(2)) // no truncated identifiers
        UserSpace.put(16, 6 << 32)
        UserSpace.put(24, 7)
        precondition(SystemInfo.call(r) == .error(2)) // [0,6,7] is not hw.pagesize
    }

    private static func wallTime(_ generator: inout SystemInfo.UUIDGenerator) {
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, uid: UInt64 = 0) -> ResultCode? {
            SystemInfo.call(.init(x0: a, x1: b, x8: number), uid: uid)
        }
        func input(_ seconds: UInt64, _ fraction: UInt64) {
            UserSpace.put(256, seconds); UserSpace.put(264, fraction)
        }
        input(.max, 0)
        precondition(call(122, 256) == .error(22))
        precondition(call(122, 0, .max, uid: 1) == .error(14))
        precondition(call(233, 4, 256, uid: 1) == .error(1))
        precondition(call(233, 0, .max, uid: 1) == .error(14))
        input(252_288_000_001, 0)
        precondition(call(233, 0, 256) == .error(22))
        input(UInt64(Int64.max), 0)
        precondition(call(140, 256) == .error(22))
        let start = clock_ticks(), uptime = SystemInfo.monotonicTicks
        input(0, 123_456_789)
        precondition(call(233, 0, 256) == .value(0))
        precondition(SystemInfo.realtime!.seconds == 0 && SystemInfo.realtime!.nanos == 123_456_000)
        precondition(Int64(bitPattern: SystemInfo.bootEpoch!) < 0 && SystemInfo.monotonicTicks == uptime)
        precondition(generator.generate(512, count: 1) == .value(0))
        precondition(UserSpace.word(512) > 0x11b2_1dd2_1381_4000 + 946684800 * 10_000_000)

        input(100, 0)
        precondition(call(122, 256) == .value(0))
        input(2, 0)
        precondition(call(140, 256) == .value(0))
        // 5 ms/s until the final second, then 500 us/s.
        precondition(SystemInfo.realtimeDeadline(302, 500_000) == start + 201_000_000)
        counter.withLock { $0 += 201_000_000 }
        precondition(call(140, 0, 512, uid: 1) == .value(0))
        precondition(UserSpace.word(512) == 0 && UserSpace.word(520) == 999_500)
        input(.max, 990_000) // -10 ms
        precondition(call(140, 256) == .value(0))
        precondition(SystemInfo.realtimeDeadline(303, 0) == start + 202_000_000)
        counter.withLock { $0 += 1_000_000 }
        precondition(SystemInfo.realtime!.seconds == 303 && SystemInfo.realtime!.nanos == 0)
        input(0, 0)
        precondition(call(140, 256, 512) == .value(0))
        precondition(UserSpace.word(512) == .max && UserSpace.word(520) == 990_500)
        precondition(SystemInfo.monotonicTicks == uptime + 202_000_000)
    }

    private static func networkTime() {
        let tx: UInt64 = 1024, out: UInt64 = 1280
        func adjust(_ modes: UInt64, uid: UInt64 = 0) -> ResultCode? {
            UserSpace.put(tx, modes)
            return SystemInfo.call(.init(x0: tx, x8: 176), uid: uid)
        }
        func read() -> ResultCode? {
            SystemInfo.call(.init(x0: out, x8: 248), uid: 1001)
        }
        precondition(SystemInfo.call(.init(x0: 4096 - 135, x8: 176)) == .error(14))
        precondition(SystemInfo.call(.init(x0: 4096 - 47, x8: 248)) == .error(14))
        precondition(adjust(0, uid: 1001) == .value(5) && UserSpace.word(tx + 40) == 0x40)
        precondition(adjust(2, uid: 1001) == .error(1))
        let begin = clock_ticks(), sample = SystemInfo.realtime!
        precondition(read() == .value(5) && UserSpace.word(out) == sample.seconds)
        precondition(UserSpace.word(out + 8) == sample.nanos && UserSpace.word(out + 40) == 5)
        precondition(UserSpace.word(out + 24) == 500_000)

        // The complete request is rejected if any unsupported control is set.
        UserSpace.put(tx + 32, 50)
        for unsupported: UInt64 in [1, 32, 64, 0x4000, 0x8000] {
            precondition(adjust(8 | unsupported) == .error(45))
        }
        UserSpace.put(tx + 40, 1)
        precondition(adjust(8 | 16) == .error(45) && read() == .value(5))
        precondition(UserSpace.word(out + 24) == 500_000)
        UserSpace.put(tx + 16, UInt64(Int64.max))
        UserSpace.put(tx + 24, 100)
        UserSpace.put(tx + 40, 0)
        UserSpace.put(tx + 48, 37)
        precondition(adjust(0x209e) == .value(0))
        precondition(UserSpace.word(tx + 16) == 32_768_000 && UserSpace.word(tx + 40) == 0x2000)
        precondition(UserSpace.word(tx + 56) == 1000 && UserSpace.word(tx + 64) == 32_500_000)
        precondition(read() == .value(0) && UserSpace.word(out + 32) == 37)
        precondition(UserSpace.word(out + 24) == 50 && UserSpace.word(out + 16) == 100)
        precondition(SystemInfo.realtimeDeadline(sample.seconds + 2, 1_000_000) == begin + 2_000_000)
        counter.withLock { $0 += 2_000_000 }
        precondition(read() == .value(0) && UserSpace.word(out + 16) == 1100)
        precondition(UserSpace.word(out) == sample.seconds + 2 && UserSpace.word(out + 8) == 1_000_000)

        // Reverse the frequency while a 500 us/s adjtime is pending. They
        // cancel exactly, without losing the queued slew or stepping time.
        UserSpace.put(256, 0)
        UserSpace.put(264, 20_000)
        precondition(SystemInfo.call(.init(x0: 256, x8: 140)) == .value(0))
        counter.withLock { $0 += 1_000_000 }
        UserSpace.put(tx + 16, UInt64(bitPattern: Int64.min))
        precondition(adjust(2) == .value(0))
        precondition(SystemInfo.realtime!.nanos == 2_000_000)
        precondition(SystemInfo.wall.correction == 19_500)
        precondition(SystemInfo.realtimeDeadline(sample.seconds + 5, 2_000_000) == begin + 5_000_000)
        counter.withLock { $0 += 2_000_000 }
        precondition(SystemInfo.realtime!.nanos == 2_000_000)
        UserSpace.put(264, 0)
        precondition(SystemInfo.call(.init(x0: 256, x8: 140)) == .value(0))
        precondition(SystemInfo.realtimeDeadline(sample.seconds + 7, 1_000_000) == begin + 7_000_000)
        counter.withLock { $0 += 2_000_000 }
        precondition(SystemInfo.realtime!.nanos == 1_000_000)
        UserSpace.put(tx + 16, 32767)
        UserSpace.put(tx + 24, UInt64(Int64.max))
        precondition(adjust(6) == .value(0))
        counter.withLock { $0 += 65_536_000_000 }
        precondition(read() == .value(0) && UserSpace.word(out + 8) == 33_767_000)
        precondition(UserSpace.word(out + 16) == UInt64(Int64.max))
        precondition(SystemInfo.wall.at(.max) != nil)
    }

    private static func rtcStartup() {
        var reads: UInt64 = 0
        let epoch: UInt64 = 0x0220_0001_0100_0000
        let value = SystemInfo.readPCClock(1_000_000, sample: {
            reads += 1
            switch reads {
            case 1...16_384: return 0 // CMOS update in progress
            case 16_385, 16_386: return 0x0221_0002_2900_0000 // invalid leap day
            case 16_387: return 0x0219_9912_3123_5959
            case 16_388: return epoch
            case 16_389: return 0 // invalidate the previous sample
            default: return epoch
            }
        }, counter: { reads })
        precondition(value == 946684800 && reads == 16_391)

        // A permanently busy device must time out, including across TSC wrap.
        reads = 0
        let missing = SystemInfo.readPCClock(1_000_000, sample: {
            reads += 1
            return 0
        }, counter: { (UInt64.max - 10) &+ 1000 * reads })
        precondition(missing == nil && reads == 100)
        precondition(SystemInfo.readPCClock(1_000_000, sample: { 0 }, counter: { 0 }) == nil)
    }

    private static func sysctlTree() {
        func call(_ mib: [UInt32], space: UInt64 = 1024, input: String? = nil,
                  expect: ResultCode = .value(0)) -> [UInt8] {
            for (i, value) in mib.enumerated() { UserSpace.put(128 + UInt64(i * 4), UInt64(value)) }
            let name = Array((input ?? "").utf8)
            if input != nil {
                precondition(UserSpace.write(256, UInt64(name.count)) { bytes in
                    for i in name.indices { bytes[i] = name[i] }
                })
            }
            UserSpace.put(64, space)
            let r = UserFrame(x0: 128, x1: UInt64(mib.count), x2: 1024, x3: 64,
                              x4: input == nil ? 0 : 256, x5: UInt64(name.count), x8: 202)
            let result = SystemInfo.sysctl(r, uid: 1001)
            precondition(result == expect, "sysctl MIB \(mib) expected \(expect), got \(result)")
            return UserSpace.read(1024, UserSpace.word(64)) { bytes in (0..<bytes.count).map { bytes[$0] } }!
        }
        func path(_ bytes: [UInt8]) -> [UInt32] {
            precondition(bytes.count % 4 == 0)
            return stride(from: 0, to: bytes.count, by: 4).map { i in
                precondition(bytes[i + 2] == 0 && bytes[i + 3] == 0)
                return UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8
            }
        }
        func resolve(_ name: String) -> [UInt32] { path(call([0, 3], input: name)) }
        precondition(resolve("kern") == [1] && resolve("hw.") == [6])
        precondition(path(call([0, 2, 1])) == [1, 1])
        precondition(path(call([0, 7, 1])) == [1, 1])
        precondition(path(call([0, 2, 1, 1, 999])) == [1, 2])
        precondition(path(call([0, 2, 1, 0x7fff_ffff])).first == 2)
        precondition(path(call([0, 7, 1, 0x7fff_ffff])) == [2])
        precondition(call([0, 7, 1], space: 3, expect: .error(12)) == [1, 0, 0])
        _ = call([0, 7, 0x7fff_ffff], expect: .error(2))
        _ = call([0, 2, 1], input: "bad", expect: .error(1))
        _ = call([0, 3], input: "hw.missing", expect: .error(2))
        _ = call([0, 3], input: "security.mac.ifoff", expect: .error(2))
        _ = call([0, 6, 1, 1], expect: .error(2))
        _ = call([1, 30], expect: .error(21))
        let page = resolve("vm.stats.vm.v_page_size")
        precondition(page.count == 4 && call(page) == [0, 16, 0, 0])
        precondition(call([0, 4] + page)[0] == 6)
        precondition(call([0, 5] + page).last == 0)
        precondition(call([6, 2]).last == 0 && call([6, 6]).count == 8)
        precondition(resolve("kern.proc.all") == [1, 14, 0])
        precondition(resolve("kern.proc.pid_td") == [1, 14, 17])
        precondition(resolve("kern.proc.filedesc") == [1, 14, 33])
        precondition(resolve("kern.proc.cwd") == [1, 14, 42])
        precondition(resolve("kern.proc.sv_name") == [1, 14, 9])
        precondition(resolve("kern.proc.groups") == [1, 14, 34])
        precondition(resolve("kern.proc.ps_strings") == [1, 14, 38])
        precondition(resolve("kern.proc.umask") == [1, 14, 39])
        precondition(resolve("kern.proc.nfds") == [1, 14, 43])
        precondition(call([0, 4, 1, 14, 0])[0] == 5)
        precondition(call([0, 4, 1, 14, 1])[0] == 1)
        precondition(resolve("kern.hostid") == [1, 11])
        precondition(resolve("kern.domainname") == [1, 22])
        precondition(resolve("kern.hostuuid") == [1, 36])
        precondition(resolve("vm.vmtotal") == [2, 1])
        precondition(resolve("user.localbase") == [8, 21])
        precondition(path(call([0, 7, 8, 20])) == [8, 21])
        precondition(path(call([0, 7, 8, 21])) == [9])
        precondition(resolve("p1003_1b.pagesize") == [9, 20])
        precondition(call([9, 20]) == [0, 16, 0, 0])
        precondition(call([9, 16]) == [16, 0, 0, 0])
        precondition(call([9, 22]) == [30, 0, 0, 0])
        precondition(call(resolve("kern.ipc.semmns")) == [84, 1, 0, 0])
        precondition(call(resolve("kern.ipc.semopm")) == [100, 0, 0, 0])
        precondition(call(resolve("kern.ipc.somaxconn")) == [8, 0, 0, 0])
        precondition(resolve("kern.clockrate") == [1, 12])
        let fast = resolve("kern.swiftbsd.smp_fastcalls")
        precondition(fast == [1, 0xff0, 0x400])
        precondition(call(fast) == Array(repeating: 0, count: 8))
        precondition(resolve("kern.swiftbsd.smp_dispatch") == [1, 0xff0, 0x401])
        precondition(call(resolve("kern.hz")) == [100, 0, 0, 0])
        precondition(call(resolve("kern.iov_max")) == [0, 4, 0, 0])
        // Walk the complete inventory, round-tripping all numeric paths,
        // including interior nodes and five-component jail names.
        var cursor: [UInt32] = []
        var seen = Set<String>()
        while true {
            let entry = path(call([0, 7] + cursor))
            precondition(cursor.lexicographicallyPrecedes(entry))
            let text = call([0, 1] + entry)
            precondition(text.last == 0)
            let name = String(decoding: text.dropLast(), as: UTF8.self)
            precondition(seen.insert(name).inserted && resolve(name) == entry, name)
            precondition(call([0, 4] + entry).count >= 5)
            precondition(call([0, 5] + entry).last == 0)
            if name == "security.bsd.map_at_zero" { break }
            cursor = entry
        }
        precondition(seen.count > 245 && seen.contains("vm.stats.vm"))
        precondition(seen.contains("security.jail.param.host.hostname"))
        precondition(!seen.contains("security.mac.ifoff") && !seen.contains("vm.swap_info.0"))
    }


    static func main() {
        rtcStartup()
        precondition(SystemInfo.unixSeconds(0x0219_7001_0100_0000) == 0)
        precondition(SystemInfo.unixSeconds(0x0220_0002_2900_0000) == 951782400)
        precondition(SystemInfo.unixSeconds(0x0020_0001_0192_0000) == 946728000) // noon
        precondition(SystemInfo.unixSeconds(0x0614_0001_0100_0000) == 946684800) // binary
        precondition(SystemInfo.unixSeconds(0x0221_0002_2900_0000) == nil)
        precondition(SystemInfo.unixSeconds(0x0220_001a_0100_0000) == nil)
        precondition(SystemInfo.unixSeconds(.max) == nil)
        SystemInfo.start()
        precondition(SystemInfo.bootEpoch == 946684800)
        var generator = SystemInfo.UUIDGenerator()
        precondition(generator.generate(128, count: 0) == .error(22))
        precondition(generator.generate(128, count: 2049) == .error(22))
        precondition(generator.generate(4088, count: 1) == .error(14))
        precondition(generator.generate(128, count: 2) == .value(0))
        let first = UserSpace.word(128)
        precondition(first == 0x11b2_1dd2_1381_4000 + 946684800 * 10_000_000)
        precondition(UserSpace.word(136) & 0x100c0 == 0x10080)
        precondition(UserSpace.word(144) == first + 1)
        precondition(generator.generate(160, count: 1) == .value(0))
        precondition(UserSpace.word(160) == first + 2 && UserSpace.word(168) == UserSpace.word(136))
        counter.withLock { $0 += 2_125_000 }
        var r = UserFrame(x0: 4, x1: 128, x8: 232)
        precondition(SystemInfo.call(r) == .value(0))
        precondition(UserSpace.word(128) == 2 && UserSpace.word(136) == 125_000_000)
        r.x0 = 0
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(128) == 946684802)
        r.x8 = 234
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(136) == 1001)
        r.x0 = 13
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(128) == 1)
        r.x0 = 999
        precondition(SystemInfo.call(r) == .error(22))
        r = UserFrame(x0: 128, x1: 160, x8: 116)
        UserSpace.put(160, .max)
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(136) == 125_000)
        precondition(UserSpace.word(160) == 0)
        r.x0 = 4081
        precondition(SystemInfo.call(r) == .error(14))

        r = UserFrame(x0: 256, x8: 240)
        precondition(SystemInfo.call(r) == .value(0))
        UserSpace.put(264, 1_000_000_000)
        precondition(SystemInfo.call(r) == .error(22))
        UserSpace.put(264, 1)
        precondition(SystemInfo.call(r) == .value(0) && clock_ticks() == 2_175_001)
        let deadline = clock_ticks() + 1_234_567
        r.x1 = 304
        precondition(SystemInfo.interruptedSleep(r, deadline: deadline) == .error(4))
        precondition(UserSpace.word(304) == 1 && UserSpace.word(312) == 234_567_000)
        r.x1 = .max
        precondition(SystemInfo.interruptedSleep(r, deadline: deadline) == .error(14))
        precondition(SystemInfo.interruptedSleep(r, deadline: clock_ticks()) == .value(0))
        let relative = UserFrame(x0: 4, x2: 256, x3: .max, x8: 244)
        precondition(SystemInfo.interruptedSleep(relative, deadline: deadline) == .value(14))
        var absolute = relative
        absolute.x1 = 1
        precondition(SystemInfo.interruptedSleep(absolute, deadline: deadline) == .value(4))
        canWait.withLock { $0 = false }
        precondition(SystemInfo.call(r) == .error(45)) // timer unavailable
        canWait.withLock { $0 = true }
        r = UserFrame(x0: 4, x1: 1, x2: 256, x8: 244)
        precondition(SystemInfo.call(r) == .value(0)) // past absolute deadline
        UserSpace.put(256, UInt64(Int64.max))
        precondition(SystemInfo.call(r) == .value(22))
        r.x2 = .max
        precondition(SystemInfo.call(r) == .value(14))

        r = UserFrame(x0: 8, x1: 2, x3: 64, x8: 202)
        UserSpace.put(8, 1 | (1 << 32)) // kern.ostype
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(64) == 8)
        r.x2 = 128
        precondition(SystemInfo.call(r) == .value(0))
        precondition(UserSpace.read(128, 8) { $0.equals("FreeBSD\0") } == true)
        UserSpace.put(64, 3)
        UserSpace.put(128, 0)
        precondition(SystemInfo.call(r) == .error(12))
        precondition(UserSpace.read(128, 4) { $0.equals("Fre\0") } == true)
        r.x1 = 25
        precondition(SystemInfo.call(r) == .error(22))
        r.x1 = 2
        r.x4 = 32
        precondition(SystemInfo.call(r) == .error(1))
        UserSpace.put(8, 3 << 32) // name2oid
        UserSpace.put(64, 16)
        let name = Array("hw.pagesize".utf8)
        r.x5 = UInt64(name.count)
        precondition(UserSpace.write(32, r.x5) { b in
            for i in name.indices { b[i] = name[i] }
        })
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(128) == 6 | (7 << 32))
        // sysctl(8) requests type metadata and the printable MIB name.
        r.x1 = 4
        r.x4 = 0
        UserSpace.put(8, 4 << 32)
        UserSpace.put(16, 6 | 7 << 32)
        UserSpace.put(64, 16)
        UserSpace.put(128, 0)
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(64) == 6)
        precondition(UserSpace.word(128) == 0x49_80000002)
        UserSpace.put(8, 1 << 32)
        UserSpace.put(64, 16)
        precondition(SystemInfo.call(r) == .value(0))
        precondition(UserSpace.read(128, 12) { $0.equals("hw.pagesize\0") } == true)
        r = UserFrame(x0: 32, x1: r.x5, x2: 128, x3: 64, x8: 570)
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(64) == 4)
        precondition(UserSpace.word(128) & 0xffff_ffff == 4096)
        let pageName = Array("hw.availpages".utf8)
        r.x1 = UInt64(pageName.count)
        UserSpace.put(64, 8)
        precondition(UserSpace.write(32, r.x1) { b in
            for i in pageName.indices { b[i] = pageName[i] }
        })
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(64) == 8)
        precondition(UserSpace.word(128) == UInt64(FrameAllocator.capacity))
        for (oid, value) in [(5, UInt64(FrameAllocator.capacity) * 4096), (12, Platform.firmwareMemory)] {
            UserSpace.put(8, 4 << 32)
            UserSpace.put(16, 6 | UInt64(oid) << 32)
            UserSpace.put(64, 8)
            UserSpace.put(128, 0)
            var query = UserFrame(x0: 8, x1: 4, x2: 128, x3: 64, x8: 202)
            precondition(SystemInfo.call(query) == .value(0) && UserSpace.word(64) == 7)
            precondition(UserSpace.word(128) == 0x554c_80000008) // CTLTYPE_ULONG, LU
            query.x0 = 16
            query.x1 = 2
            UserSpace.put(64, 8)
            precondition(SystemInfo.call(query) == .value(0) && UserSpace.word(128) == value)
            query.x4 = 128
            query.x5 = 8
            precondition(SystemInfo.call(query) == .error(1))
        }
        let exterr = Array("kern.features.exterr_strings".utf8)
        r.x1 = UInt64(exterr.count)
        precondition(UserSpace.write(32, r.x1) { b in
            for i in exterr.indices { b[i] = exterr[i] }
        })
        precondition(SystemInfo.call(r) == .value(0))
        precondition(UserSpace.word(128) & 0xffff_ffff == 1)
        let pidName = Array("kern.pid_max".utf8)
        r.x1 = UInt64(pidName.count)
        precondition(UserSpace.write(32, r.x1) { b in
            for i in pidName.indices { b[i] = pidName[i] }
        })
        precondition(SystemInfo.call(r) == .value(0))
        precondition(UserSpace.word(128) & 0xffff_ffff == 17)
        r.x1 -= 1
        precondition(SystemInfo.call(r) == .error(2))
        r.x0 = .max
        precondition(SystemInfo.call(r) == .error(14))
        r = UserFrame(x0: 8, x1: 2, x2: 128, x3: 64, x8: 202)
        UserSpace.put(8, 1 | 37 << 32)
        UserSpace.put(64, 512)
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(64) == 256)
        precondition(UserSpace.word(128) == cpu_random() && UserSpace.word(376) == cpu_random())
        UserSpace.put(64, 3)
        UserSpace.put(128, 0)
        precondition(SystemInfo.call(r) == .value(0) && UserSpace.word(128) == 0x030201)
        startupQueries()
        wallTime(&generator)
        networkTime()
        sysctlTree()
        print("System information and clock tests passed")
    }
}
