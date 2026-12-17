// No network device is available in these AF_LOCAL tests. The real
// socket, descriptor, path, permission and stream queue code is linked.
struct NetworkDriver {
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

    static func main() {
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
        precondition(call(97, 1, 1, 1) == .error(43))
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
        precondition(call(120, 4, 832, 17) == .error(22))
        precondition(call(121, 6, 832, 17) == .error(22))
        precondition(call(121, 6, 832, 2) == .value(8) && fs.readiness(4, 1) == 1)
        precondition(call(29, 4, 912, 8, 2) == .value(8) && UserSpace.word(912) == 0x5566_7788_1122_3344)
        put(832, 928); put(848, 8191)
        precondition(call(120, 4, 832, 2) == .error(14)) // no bytes consumed
        put(848, 936)
        precondition(call(120, 4, 832, 2) == .value(8))
        precondition(UserSpace.word(928, 4) == 0x1122_3344 && UserSpace.word(936, 4) == 0x5566_7788)
        for i in stride(from: 960, to: 1008, by: 8) { put(i, 0) }
        put(976, 832); put(984, 2); put(1000, 16)
        precondition(call(28, 4, 960) == .error(45)) // SCM_RIGHTS unsupported
        put(1000, 0)
        precondition(call(28, 4, 960) == .value(8))
        precondition(call(27, 6, 960) == .value(8) && UserSpace.word(1000) == 0)
        #if XFCE
        precondition(call(90, 3, 63) == .value(63) && call(90, 3, 64) == .error(9))
        precondition(call(6, 63) == .value(0))
        // One LP64 SCM_CREDS. Neither the bytes supplied by the user nor
        // the connect-time identity should be trusted by the receiver.
        put(984, 1); put(992, 1088); put(1000, 104)
        put(1088, 100, 4); put(1092, 0xffff, 4); put(1096, 1, 4)
        precondition(call(28, 4, 960) == .error(45)) // SCM_RIGHTS
        put(1096, 3, 4); put(1104, 0xffff_ffff)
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
        precondition(call(27, 6, 960) == .value(4) && UserSpace.word(1216, 4) == 44)
        precondition(UserSpace.word(1000, 4) == 20 && UserSpace.word(1004, 4) == 0x20) // MSG_CTRUNC
        put(992, 1088); put(1000, 104)
        for _ in 0..<8 { precondition(call(28, 4, 960) == .value(4)) }
        precondition(call(28, 4, 960) == .error(55))
        for _ in 0..<8 { precondition(call(3, 6, 1280, 8) == .value(4)) }
        precondition(call(3, 6, 1280, 8) == .error(35))
        #endif
        precondition(call(98, 5, 128, length) == .value(0))
        precondition(call(41, 3) == .value(7))
        precondition(call(6, 3) == .value(0) && fs.readiness(7, 1) == 1)
        precondition(call(10, 130) == .value(0))
        precondition(call(97, 1, 1) == .value(3))
        precondition(call(104, 3, 128, length) == .value(0)) // separate inode
        precondition(call(6, 7) == .value(0))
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
        let pairCapacity = 64
        #else
        let pairCapacity = 16
        #endif
        fs.onExit()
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
