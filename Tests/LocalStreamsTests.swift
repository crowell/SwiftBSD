// No network device is available in these AF_LOCAL tests. The real
// socket, descriptor, path, permission and stream queue code is linked.
struct NetworkDriver {
    func replenish() {}
    let mac: UInt64 = 0
    let online = false
    func start() -> Bool { false }
    func receive(_ packet: inout NetworkFrame) -> Bool { false }
    func transmit(_ packet: NetworkFrame) -> Bool { false }
}

enum SystemInfo {
    static let frequency: UInt64 = 1000
    static let monotonicTicks: UInt64 = 1
    static let bootEpoch: UInt64? = nil
}

@main
struct LocalStreamsTests {
    static func put(_ offset: Int, _ value: UInt64, _ count: Int = 8) {
        for i in 0..<count { UserSpace.memory[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }

    static func relativeSockets() {
        var fs = Filesystem()
        defer { fs.onExit() }
        var uid: UInt64 = 501
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) -> ResultCode? {
            let r = UserFrame(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: n)
            return fs.localCall(r, uid: uid, pid: 40) ?? fs.call(r, uid: uid)
        }
        func path(_ value: String, _ at: Int = 64) -> UInt64 {
            let bytes = Array(value.utf8) + [0]
            UserSpace.memory.replaceSubrange(at..<(at + bytes.count), with: bytes)
            return UInt64(at)
        }
        func name(_ text: String) -> UInt64 {
            // SUN_LEN omits the NUL. Pass one for the empty pathname.
            let length = UInt64(2 + max(1, text.utf8.count))
            put(256, length | 0x100, 2)
            _ = path(text, 258)
            return length
        }
        precondition(call(136, path("/tmp/at-dir"), 0o755) == .value(0))
        precondition(call(5, 64, 0x20000) == .value(3))
        precondition(call(97, 1, 1) == .value(4))
        precondition(call(97, 1, 1) == .value(5))
        let n = name("sock")
        precondition(call(538, 3, 4, 8191, n) == .error(14))
        precondition(call(538, 3, 4, 256, 256) == .error(63))
        precondition(call(539, 3, 5, 256, 107) == .error(22))
        precondition(call(538, 3, 99, 256, n) == .error(9))
        precondition(call(539, 3, 3, 256, n) == .error(38))
        precondition(call(538, 99, 4, 256, n) == .error(9))
        precondition(call(539, 99, 5, 256, n) == .error(9))
        precondition(call(539, 3, 5, 256, n) == .error(2))
        uid = 502
        precondition(call(538, 3, 4, 256, n) == .error(13))
        uid = 501
        precondition(call(538, 3, 4, 256, n) == .value(0))
        precondition(call(538, 3, 4, 256, n) == .error(22))
        precondition(call(538, 3, 5, 256, n) == .error(48))
        precondition(call(539, 3, 5, 256, n) == .error(61))
        precondition(call(106, 4, 1) == .value(0))
        precondition(call(128, 64, path("/tmp/renamed", 128)) == .value(0))
        precondition(call(502, 258, 3, path("link")) == .value(0))
        let link = name("link")
        precondition(call(538, 3, 5, 256, link) == .error(48))
        uid = 502
        precondition(call(539, 3, 5, 256, link) == .error(13))
        uid = 501
        precondition(call(539, 3, 5, 256, link) == .value(0))
        precondition(call(539, 99, 5, 256, link) == .error(56))
        precondition(fs.readiness(4, 1) == 1 && call(30, 4) == .value(6))
        precondition(call(13, 3) == .value(0))
        precondition(call(10, path("link")) == .value(0) && call(10, path("sock")) == .value(0))
        precondition(call(4, 6, 258, 4) == .value(4) && call(3, 5, 512, 4) == .value(4))
        precondition(UserSpace.word(512, 4) == 0x6b6e696c)
        for fd in 4...6 { precondition(call(6, UInt64(fd)) == .value(0)) }

        // Both sign-extended and zero-extended AT_FDCWD are int(-100).
        precondition(call(97, 1, 1) == .value(4) && call(97, 1, 1) == .value(5))
        precondition(call(539, 3, 5, 256, name("")) == .error(38))
        precondition(call(539, .max - 99, 5, 256, 3) == .error(2))
        precondition(call(538, .max - 99, 4, 256, name("new")) == .value(0))
        precondition(call(106, 4, 1) == .value(0))
        precondition(call(539, 0xffff_ff9c, 5, 256, 5) == .value(0))
        precondition(call(30, 4) == .value(6))
        precondition(call(10, path("new")) == .value(0))
        precondition(call(12, path("/")) == .value(0) && call(6, 3) == .value(0))
        precondition(call(137, 128) == .value(0))
    }

    static func rights() {
        var fs = Filesystem()
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) -> ResultCode? {
            let frame = UserFrame(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: number)
            return fs.localCall(frame, uid: 0, pid: 41) ?? fs.call(frame)
        }
        func send(_ fd: UInt64, second: UInt64? = nil) -> ResultCode? {
            put(288, 512); put(296, 24)
            put(512, second == nil ? 20 : 24, 4)
            put(528, fd, 4); put(532, second ?? 0, 4)
            return call(28, 3, 256)
        }
        func receive(_ flags: UInt64 = 0, capacity: UInt64 = 24, address: UInt64 = 1024) -> ResultCode? {
            put(288, address); put(296, capacity)
            return call(27, 4, 256, flags)
        }

        precondition(call(135, 1, 1, 0, 8191) == .error(14))
        precondition(call(135, 1, 1, 0, 64) == .value(0))
        precondition(UserSpace.word(64, 4) == 3 && UserSpace.word(68, 4) == 4)
        for i in stride(from: 256, to: 304, by: 8) { put(i, 0) }
        put(272, 368); put(280, 1); put(368, 448); put(376, 1)
        put(516, 0xffff, 4); put(520, 1, 4)
        precondition(send(0) == .error(45) && send(3) == .error(45)) // console and socket cycles
        precondition(send(4) == .error(45) && send(.max) == .error(9))

        // SCM_RIGHTS may carry output-only console descriptions, with
        // neither input nor terminal-control rights. Other descriptor
        // transfer paths and the original grant are unchanged.
        precondition(fs.transferable(1) == .error(45))
        precondition(send(1) == .value(1) && receive() == .value(1))
        precondition(UserSpace.word(1040, 4) == 5 && fs.capability(1)?.restricted == false)
        func denial(_ fd: UInt64, _ number: UInt64, _ arg: UInt64 = 0) -> ResultCode? {
            fs.capabilityDenial(UserFrame(x0: fd, x1: arg, x2: 0, x3: 0, x4: 0, x5: 0, x8: number), pid: 41)
        }
        precondition(denial(5, 4) == nil && denial(5, 551) == nil)
        precondition(denial(5, 3) == .error(93))
        precondition(denial(5, 54, 0x802c7414) == .error(93))
        precondition(denial(5, 92, 4) == .error(93))
        precondition(call(41, 5) == .value(6) && denial(6, 54, 0x802c7414) == .error(93))
        // An already-limited descriptor cannot regain writes on re-send.
        put(1600, (1 << 57) | 0x80000); put(1608, 1 << 58)
        precondition(fs.capabilityCall(UserFrame(x0: 6, x1: 1600, x2: 0, x3: 0, x4: 0, x5: 0, x8: 533)) == .value(0))
        precondition(send(6) == .value(1) && receive() == .value(1))
        precondition(denial(7, 4) == .error(93) && denial(7, 551) == nil)
        for i in 5...7 { precondition(call(6, UInt64(i)) == .value(0)) }

        // Both limits are checked before bytes or references are queued.
        let null = Array("/dev/null".utf8) + [0]
        UserSpace.memory.replaceSubrange(1792..<(1792 + null.count), with: null)
        precondition(call(5, 1792, 2) == .value(5))
        for (count, descriptor) in [(33, 5), (9, 1)] {
            put(288, 512); put(296, UInt64((16 + 4 * count + 7) & ~7))
            put(512, UInt64(16 + 4 * count), 4)
            for i in 0..<count { put(528 + i * 4, UInt64(descriptor), 4) }
            precondition(call(28, 3, 256) == .error(40) && fs.readiness(4, 1) == 0)
        }
        precondition(call(6, 5) == .value(0))

        // Transfer a connected socket, retaining its ioctl grant even
        // after the original descriptor is closed and its slot reused.
        precondition(call(135, 1, 1, 0, 64) == .value(0))
        func limit(_ fd: UInt64, _ command: UInt64) -> ResultCode {
            put(1400, command)
            return fs.capabilityCall(UserFrame(x0: fd, x1: 1400, x2: 1, x3: 0, x4: 0, x5: 0, x8: 534))
        }
        precondition(limit(5, 0x1234) == .value(0))
        precondition(send(5) == .value(1))
        // fd 4 now holds a reference to fd 5. A reversed transfer
        // into fd 5 would leave a cycle once both ends were closed.
        put(528, 4, 4)
        precondition(call(28, 6, 256) == .error(45))
        precondition(call(6, 5) == .value(0))
        precondition(limit(6, 0x5678) == .value(0))
        precondition(receive() == .value(1) && UserSpace.word(1040, 4) == 5)
        precondition(fs.permittedIoctl(fs.capability(5)!, 0x1234))
        precondition(!fs.permittedIoctl(fs.capability(5)!, 0x5678))
        precondition(call(6, 5) == .value(0) && call(6, 6) == .value(0))

        // Two references to an unlinked file, sharing its open offset.
        let path = Array("/tmp/rights".utf8) + [0]
        UserSpace.memory.replaceSubrange(1800..<(1800 + path.count), with: path)
        let initial = fs.temporaryUsage.used
        precondition(call(5, 1800, 0xa02, 0o600) == .value(5))
        precondition(call(10, 1800) == .value(0))
        put(2016, 0x1234)
        precondition(call(4, 5, 2016, 2) == .value(2))
        precondition(call(478, 5) == .value(0))
        precondition(send(5, second: 99) == .error(9) && fs.readiness(4, 1) == 0)
        put(368, 8192)
        precondition(send(5) == .error(14))
        put(368, 448)
        precondition(send(5, second: 5) == .value(1))
        precondition(call(6, 5) == .value(0) && fs.temporaryUsage.used == initial + 1)
        precondition(receive(2) == .value(1) && UserSpace.word(300, 4) == 0x20)
        precondition(receive(address: 8191) == .error(14))
        put(368, 8192)
        precondition(receive() == .error(14) && call(6, 5) == .error(9))
        put(368, 448)
        precondition(receive(0x440000) == .value(1) && UserSpace.word(296) == 24)
        precondition(UserSpace.word(1024, 4) == 24 && UserSpace.word(1032, 4) == 1)
        precondition(UserSpace.word(1040, 4) == 5 && UserSpace.word(1044, 4) == 6)
        precondition(call(92, 5, 1) == .value(5) && call(92, 6, 1) == .value(5))
        precondition(call(3, 5, 2048, 1) == .value(1) && UserSpace.memory[2048] == 0x34)
        precondition(call(3, 6, 2048, 1) == .value(1) && UserSpace.memory[2048] == 0x12)
        var child = fs
        child.onFork()
        precondition(child.call(UserFrame(x0: 5, x1: 1, x2: 0, x3: 0, x4: 0, x5: 0, x8: 92)) == .error(9))
        child.onExit()
        fs.onExec()
        precondition(fs.temporaryUsage.used == initial)

        // Failed delivery disposes of the entire record. A plain read,
        // short control buffer, SHUT_RD and EMFILE must not leak pipe ends.
        for mode in 0..<4 {
            precondition(call(542, 64) == .value(0))
            precondition(send(5, second: 5) == .value(1) && call(6, 5) == .value(0))
            switch mode {
            case 0:
                precondition(receive(capacity: 20) == .value(1))
                precondition(UserSpace.word(296, 4) == 0 && UserSpace.word(300, 4) == 0x20)
            case 1:
                let limit = fs.descriptorLimit
                fs.descriptorLimit = 6
                precondition(receive() == .error(24))
                fs.descriptorLimit = limit
                precondition(call(3, 4, 448, 1) == .value(1))
            case 2: precondition(call(3, 4, 448, 1) == .value(1))
            default: precondition(call(134, 4, 0) == .value(0))
            }
            precondition(call(3, 6, 448, 1) == .value(0) && call(6, 6) == .value(0))
        }
        precondition(call(6, 3) == .value(0) && call(6, 4) == .value(0))

        // Drop a whole chain without receiving any sockets. Repeating it
        // would exhaust the stream/pipe tables if even one chain leaked.
        for _ in 0..<8 {
            precondition(call(135, 1, 1, 0, 64) == .value(0))
            let root = UserSpace.word(68, 4)
            var writer = UserSpace.word(64, 4)
            func forward(_ fd: UInt64) -> ResultCode? {
                put(288, 512); put(296, 24); put(512, 24, 4)
                put(528, fd, 4); put(532, fd, 4)
                return call(28, writer, 256)
            }
            for _ in 0..<10 {
                precondition(call(135, 1, 1, 0, 64) == .value(0))
                let child = UserSpace.word(68, 4)
                precondition(forward(child) == .value(1))
                precondition(call(6, child) == .value(0) && call(6, writer) == .value(0))
                writer = UserSpace.word(64, 4)
                precondition(forward(root) == .error(45)) // back edge
            }
            precondition(call(542, 64) == .value(0))
            let read = UserSpace.word(64, 4), write = UserSpace.word(68, 4)
            precondition(forward(write) == .value(1))
            precondition(call(6, write) == .value(0) && call(6, writer) == .value(0))
            precondition(call(3, read, 448, 1) == .error(35))
            precondition(call(6, root) == .value(0))
            precondition(call(3, read, 448, 1) == .value(0) && call(6, read) == .value(0))
        }
        fs.onExit()
    }

    static func datagrams() {
        var fs = Filesystem()
        defer { fs.onExit() }
        var uid: UInt64 = 501
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, _ e: UInt64 = 0, _ f: UInt64 = 0) -> ResultCode? {
            let r = UserFrame(x0: a, x1: b, x2: c, x3: d, x4: e, x5: f, x8: n)
            return fs.localCall(r, uid: uid, pid: 40) ?? fs.call(r, uid: uid)
        }
        let alias = Array("/dev/log".utf8) + [0]
        UserSpace.memory.replaceSubrange(64..<(64 + alias.count), with: alias)
        precondition(call(58, 64, 256, 100) == .value(12))
        precondition(UserSpace.memory[256..<268].elementsEqual("/var/run/log".utf8))
        let path = Array("/tmp/dgram".utf8)
        let length = UInt64(2 + path.count)
        put(64, length | 0x100, 2)
        UserSpace.memory.replaceSubrange(66..<(66 + path.count), with: path)
        put(66 + path.count, 0, 1)
        for fd in 3...5 { precondition(call(97, 1, 0x2000_0002) == .value(UInt64(fd))) }
        precondition(call(124, 3, 0o600) == .value(0))
        precondition(call(104, 3, 64, length) == .value(0))
        precondition(call(104, 4, 64, length) == .error(48))
        uid = 502
        precondition(call(98, 4, 64, length) == .error(13))
        precondition(call(133, 4, 64, 1, 0, 64, length) == .error(13))
        uid = 501
        precondition(call(98, 4, 64, length) == .value(0))
        precondition(call(98, 5, 64, length) == .value(0))
        precondition(fs.readiness(3, 5) == 4)

        // Fault after allocating two blocks: no partial publication or
        // leaked blocks even after more than one pool's worth of retries.
        put(128, 512); put(136, 900)
        put(144, .max); put(152, 8)
        for _ in 0..<600 { precondition(call(121, 4, 128, 2) == .error(14)) }
        precondition(fs.readiness(3, 5) == 4)
        put(144, 64)
        precondition(call(121, 4, 128, 2) == .value(908))
        precondition(call(29, 3, 2048, 2, 2) == .value(2))
        // The peeked datagram stays first when the next sender activates.
        precondition(call(4, 5, 64, 1) == .value(1))
        precondition(call(3, 3, 2048, 1024) == .value(908))
        precondition(UserSpace.word(2948, 8) == UserSpace.word(64, 8))
        precondition(call(3, 3, 2048, 1) == .value(1))

        put(200, 1024)
        precondition(call(105, 4, 0xffff, 0x1001, 200, 4) == .value(0))
        precondition(call(4, 4, 512, 1008) == .value(1008))
        precondition(call(4, 4, 512, 1) == .error(55))
        precondition(call(4, 5, 512, 1) == .value(1))
        precondition(call(6, 3) == .value(0))
        precondition(call(4, 4, 512, 1) == .error(54))
        precondition(call(4, 4, 512, 1) == .error(39))
        precondition(call(98, 4, 64, length) == .error(61))
        precondition(call(10, 66) == .value(0))
        // Self-connected cleanup cannot leave an outgoing queue attached
        // to a newly allocated socket that reuses the same table slot.
        precondition(call(104, 4, 64, length) == .value(0))
        precondition(call(98, 4, 64, length) == .value(0))
        precondition(call(4, 4, 0, 0) == .value(0))
        precondition(call(6, 4) == .value(0))
        precondition(call(97, 1, 2) == .value(3) && fs.readiness(3, 5) == 4)
        precondition(call(10, 66) == .value(0))
    }

    static func main() {
        datagrams()
        var fs = Filesystem()
        fs.groups = GroupSet(77)
        fs.groups.insert(78)
        var uid: UInt64 = 501
        var pid: UInt64 = 42
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, _ e: UInt64 = 0, _ f: UInt64 = 0) -> ResultCode? {
            let frame = UserFrame(x0: a, x1: b, x2: c, x3: d, x4: e, x5: f, x8: number)
            return fs.localCall(frame, uid: uid, pid: pid, realUID: 648, realGID: 51) ?? fs.call(frame, uid: uid)
        }
        let path = Array("/tmp/.X11-unix".utf8) + [0]
        UserSpace.memory.replaceSubrange(64..<(64 + path.count), with: path)
        precondition(call(136, 64, 0o777) == .value(0))
        let name = Array("/tmp/.X11-unix/X1".utf8)
        let length = UInt64(name.count + 2)
        put(128, length | 0x100, 2)
        UserSpace.memory.replaceSubrange(130..<(130 + name.count), with: name)
        // SUN_LEN excludes the trailing NUL. Bytes beyond are not a pathname.
        put(128 + Int(length), 88, 1)
        precondition(call(97, 1, 1, 1) == .value(3) && call(6, 3) == .value(0))
        precondition(call(97, 1, 0x2000_0001) == .value(3))
        precondition(call(106, 3, 9) == .error(22))
        precondition(call(104, 3, 128, 2) == .error(22))
        precondition(call(104, 3, 128, 107) == .error(22))
        precondition(call(104, 3, 8191, length) == .error(14))
        precondition(call(104, 3, 128, length) == .value(0))
        put(128 + Int(length), 0, 1)
        precondition(call(5, 130, 0) == .error(45))
        precondition(call(479, 130, 20) == .error(22))
        precondition(call(552, .max - 99, 130, 320) == .value(0))
        precondition(UserSpace.word(344, 2) == 0o140755)
        precondition(call(97, 1, 1) == .value(4))
        precondition(call(104, 4, 128, length) == .error(48))
        precondition(call(98, 4, 128, length) == .error(61))
        precondition(call(106, 3, 1) == .value(0))
        precondition(call(30, 3) == .error(35) && fs.readiness(3, 5) == 0)
        uid = 502
        pid = 43
        precondition(call(98, 4, 128, length) == .error(13))
        precondition(call(10, 130) == .error(13))
        uid = 501
        precondition(call(15, 130, 0o777) == .value(0))
        uid = 502
        precondition(call(98, 4, 128, length) == .value(0))
        precondition(fs.readiness(3, 5) == 1)
        precondition(call(97, 1, 1) == .value(5))
        precondition(call(98, 5, 128, length) == .error(61)) // backlog full
        uid = 501
        pid = 42
        put(624, 106)
        precondition(call(30, 3, 8191, 624) == .error(14))
        precondition(call(541, 3, 640, 624, 0x1000_0000) == .value(6))
        precondition(UserSpace.word(624, 4) == 16 && UserSpace.word(640, 2) == 0x110)
        precondition(call(92, 6, 1) == .value(1) && fs.readiness(3, 5) == 0)
        put(624, 106)
        precondition(call(31, 4, 640, 624) == .value(0))
        precondition(UserSpace.word(624, 4) == length && Array(UserSpace.memory[642..<(642 + name.count)]) == name)
        // LOCAL_PEERCRED snapshots server credentials at listen and
        // client credentials at connect, including groups and PID.
        for fd: UInt64 in [4, 6] {
            for option: UInt64 in [0x1001, 0x1002] {
                put(624, 8)
                put(640, .max)
                precondition(call(118, fd, 0xffff, option, 640, 624) == .value(0))
                precondition(UserSpace.word(624, 4) == 4 && UserSpace.word(640, 4) == 16384)
                precondition(UserSpace.word(644, 4) == 0xffff_ffff)
            }
            put(624, 88)
            precondition(call(118, fd, 0, 1, 640, 624) == .value(0))
            precondition(UserSpace.word(644, 4) == (fd == 4 ? 501 : 502))
            precondition(UserSpace.word(720, 4) == (fd == 4 ? 42 : 43))
            precondition(UserSpace.word(648, 2) == 2 && UserSpace.word(652, 4) == 77)
            precondition(UserSpace.word(656, 4) == 78)
        }
        put(700, 1, 4)
        precondition(call(105, 6, 0xffff, 0x800, 700, 4) == .value(0) && fs.suppressesSignal(6))
        precondition(call(3, 4, 912, 8) == .error(35))
        put(800, 0x1122_3344)
        put(808, 0x5566_7788)
        put(832, 800); put(840, 4); put(848, 808); put(856, 4)
        // Cover the first overflow vector, tmux's launch message and
        // UIO_MAXIOV. Each vector contributes one distinct byte.
        let scratch = UserSpace.memory.count
        UserSpace.memory += [UInt8](repeating: 0, count: 1024 * 16)
        for count in [17, 73, 1024] {
            for i in 0..<count {
                put(4096 + i, UInt64(i), 1)
                put(scratch + 16 * i, UInt64(4096 + i))
                put(scratch + 16 * i + 8, 1)
            }
            let n = UInt64(count)
            precondition(call(121, 6, UInt64(scratch), n) == .value(n))
            for i in 0..<count { put(scratch + 16 * i, UInt64(6144 + i)) }
            precondition(call(120, 4, UInt64(scratch), n) == .value(n))
            precondition(UserSpace.memory[4096..<(4096 + count)].elementsEqual(
                         UserSpace.memory[6144..<(6144 + count)]))
        }
        UserSpace.memory.removeSubrange(scratch...)
        precondition(call(120, 4, 832, 1025) == .error(22))
        precondition(call(121, 6, 832, 1025) == .error(22))
        precondition(call(121, 6, 832, 2) == .value(8) && fs.readiness(4, 1) == 1)
        precondition(call(29, 4, 912, 8, 2) == .value(8) && UserSpace.word(912) == 0x5566_7788_1122_3344)
        put(832, 928); put(848, 8191)
        precondition(call(120, 4, 832, 2) == .error(14)) // no bytes consumed
        put(848, 936)
        precondition(call(120, 4, 832, 2) == .value(8))
        precondition(UserSpace.word(928, 4) == 0x1122_3344 && UserSpace.word(936, 4) == 0x5566_7788)
        for i in stride(from: 960, to: 1008, by: 8) { put(i, 0) }
        put(976, 832); put(984, 2); put(1000, 16)
        precondition(call(28, 4, 960) == .error(14)) // null ancillary pointer
        put(1000, 0)
        precondition(call(28, 4, 960) == .value(8))
        precondition(call(27, 6, 960) == .value(8) && UserSpace.word(1000) == 0)
        #if XFCE
        precondition(Filesystem.descriptorStride == 16 && fs.descriptorLimit == 384)
        precondition(call(90, 3, 383) == .value(383) && call(90, 3, 384) == .error(9))
        precondition(call(6, 383) == .value(0))
        // One LP64 SCM_CREDS. Neither the bytes supplied by the user nor
        // the connect-time identity should be trusted by the receiver.
        put(984, 1); put(992, 1088); put(1000, 152)
        put(1088, 148, 4); put(1092, 0xffff, 4); put(1096, 1, 4)
        precondition(call(28, 4, 960) == .error(40)) // oversized SCM_RIGHTS
        put(1000, 104); put(1088, 100, 4); put(1096, 3, 4); put(1104, 0xffff_ffff)
        put(992, 8191)
        precondition(call(28, 4, 960) == .error(14))
        put(992, 1088)
        precondition(call(4, 4, 928, 1) == .value(1))
        precondition(call(28, 4, 960) == .value(4))
        pid = 44
        precondition(call(28, 4, 960) == .value(4))
        pid = 42
        put(992, 1200)
        precondition(call(27, 6, 960, 2) == .value(1) && UserSpace.word(1000) == 0)
        precondition(call(3, 6, 1280, 1) == .value(1)) // unlabelled prefix
        put(992, 8191); put(1000, 104)
        precondition(call(27, 6, 960) == .error(14))
        put(992, 1200)
        for flags: UInt64 in [2, 0] { // MSG_PEEK and consume
            put(1000, 104)
            precondition(call(27, 6, 960, flags) == .value(4))
            precondition(UserSpace.word(1000) == 104 && UserSpace.word(1200, 4) == 100)
            precondition(UserSpace.word(1204, 4) == 0xffff && UserSpace.word(1208, 4) == 3)
            precondition(UserSpace.word(1216, 4) == 42 && UserSpace.word(1220, 4) == 648)
            precondition(UserSpace.word(1224, 4) == 501 && UserSpace.word(1228, 4) == 51)
            precondition(UserSpace.word(1232, 2) == 2 && UserSpace.word(1236, 4) == 77)
            precondition(UserSpace.word(1240, 4) == 78)
        }
        put(1000, 20)
        precondition(call(27, 6, 960) == .value(4) && UserSpace.word(1216, 4) == 42)
        precondition(UserSpace.word(1000, 4) == 0 && UserSpace.word(1004, 4) == 0x20) // whole records only
        put(992, 1088); put(1000, 104)
        for _ in 0..<8 { precondition(call(28, 4, 960) == .value(4)) }
        precondition(call(28, 4, 960) == .error(55))
        for _ in 0..<8 { precondition(call(3, 6, 1280, 8) == .value(4)) }
        precondition(call(3, 6, 1280, 8) == .error(35))
        #endif
        precondition(call(98, 5, 128, length) == .value(0))
        // Pass a pipe to a connection that will never be accepted.
        precondition(call(542, 1520) == .value(0))
        put(992, 1088); put(1000, 24); put(984, 1)
        put(1088, 20, 4); put(1092, 0xffff, 4); put(1096, 1, 4); put(1104, 7, 4)
        precondition(call(28, 5, 960) == .value(4))
        precondition(call(6, 7) == .value(0))
        precondition(call(3, 8, 1552, 1) == .error(35))
        precondition(call(41, 3) == .value(7))
        precondition(call(6, 3) == .value(0) && fs.readiness(7, 1) == 1)
        precondition(call(10, 130) == .value(0))
        precondition(call(97, 1, 1) == .value(3))
        precondition(call(104, 3, 128, length) == .value(0)) // separate inode
        precondition(call(6, 7) == .value(0))
        precondition(call(3, 8, 1552, 1) == .value(0) && call(6, 8) == .value(0))
        precondition(call(3, 5, 912, 8) == .value(0)) // listener closed while queued
        precondition(call(134, 6, 1) == .value(0))
        precondition(call(3, 4, 912, 8) == .value(0))
        precondition(call(4, 6, 912, 8) == .error(32))
        precondition(call(10, 130) == .value(0))
        #if XFCE
        // libICE locks a temporary authority file by hard linking it.
        let lock = Array("/tmp/ice-c".utf8) + [0]
        let alias = Array("/tmp/ice-l".utf8) + [0]
        UserSpace.memory.replaceSubrange(1408..<(1408 + lock.count), with: lock)
        UserSpace.memory.replaceSubrange(1440..<(1440 + alias.count), with: alias)
        precondition(call(5, 1408, 0x0a02, 0o600) == .value(7))
        precondition(call(4, 7, 928, 4) == .value(4))
        uid = 502
        precondition(call(9, 1408, 1440) == .error(1))
        uid = 501
        precondition(call(9, 1408, 1440) == .value(0))
        precondition(call(9, 1408, 1440) == .error(17))
        precondition(call(552, .max - 99, 1440, 1600) == .value(0) && UserSpace.word(1616) == 2)
        let inode = UserSpace.word(1608)
        precondition(call(10, 1408) == .value(0) && call(6, 7) == .value(0))
        precondition(call(552, .max - 99, 1440, 1600) == .value(0) && UserSpace.word(1616) == 1)
        precondition(UserSpace.word(1608) == inode && UserSpace.word(1712) == 4)
        precondition(call(10, 1440) == .value(0))
        let pairCapacity = 192
        #else
        let pairCapacity = 16
        #endif
        fs.onExit()
        rights()
        relativeSockets()
        // No endpoint leaks. Socket pairs share the queue pool with pipes.
        // A failed extra allocation must leave the pool usable.
        for _ in 0..<2 {
            var pairs: [Int] = []
            for _ in 0..<pairCapacity {
                guard let pair = Pipes.allocate(socket: true) else { preconditionFailure() }
                pairs.append(pair.0)
                pairs.append(pair.1)
            }
            precondition(Pipes.allocate() == nil)
            for endpoint in pairs { Pipes.release(endpoint) }
        }
        print("AF_LOCAL stream lifecycle, credentials and shared queues passed")
    }
}
