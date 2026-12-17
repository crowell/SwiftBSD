#if NETWORK && INTERFACES
// Use the same mock user page and NIC as NetworkTests.
extension Span where Element == UInt8 {
    func equals(_ text: String) -> Bool {
        let bytes = text.utf8Span.span
        guard bytes.count == count else { return false }
        for i in 0..<count where self[i] != bytes[i] { return false }
        return true
    }
}

enum InterfacesTests {
    static func run() {
        precondition(Network.initialize())
        UserSpace.page = [UInt8](repeating: 0, count: 4096)
        let put = UserSpace.put
        let get = UserSpace.get
        func open(_ family: UInt64, _ type: UInt64) -> ResultCode {
            Interfaces.open(family: family, type: type, protocolNumber: 0, uid: 1000)
        }
        func call(_ r: UserFrame) -> ResultCode {
            Interfaces.call(r, index: 0, nonblocking: true)
        }

        precondition(open(1, 2) == .value(0))
        put(64, 0x3074_656e_7476) // vtnet0
        let index = UserFrame(x1: 0xc020_6920, x2: 64, x8: 54)
        precondition(call(index) == .value(0) && get(80, 4) == 2)
        precondition(Interfaces.ioctl(0xc020_6921, 64) == .value(0))
        precondition(get(80, 8) == 0x0f02_000a_0000_0210)
        precondition(Interfaces.ioctl(0xc020_6920, 4080) == .error(14))
        put(64, 0x6461_62)
        precondition(call(index) == .error(6))
        Interfaces.close(0)

        precondition(open(38, 1) == .error(43))
        precondition(open(38, 3) == .value(0))
        precondition(Interfaces.poll(0, 0x145) == 4)
        precondition(call(UserFrame(x1: 512, x2: 512, x8: 3)) == .error(35))
        precondition(call(UserFrame(x1: 64, x2: 513, x8: 4)) == .error(40))
        precondition(call(UserFrame(x1: 64, x2: 15, x8: 4)) == .error(22))
        precondition(call(UserFrame(x1: 4095, x2: 16, x8: 4)) == .error(14))
        put(64, 0x0305_0012_0000_0020) // RTM_GETLINK, REQUEST | DUMP | ACK
        put(72, 99)
        put(80, 0)
        put(88, 0)
        let send = UserFrame(x1: 64, x2: 32, x8: 133)
        precondition(call(send) == .value(32))
        precondition(call(send) == .error(55)) // still pending
        let links = Interfaces.count(0)
        precondition(links == 160 && Interfaces.poll(0, 5) == 1)
        precondition(call(UserFrame(x3: 0x12, x8: 29)) == .value(links)) // PEEK | TRUNC
        precondition(call(UserFrame(x1: 4095, x2: 100, x8: 3)) == .error(14))
        precondition(Interfaces.count(0) == links)
        put(144, 192) // recvmsg with two vectors, splitting nlmsghdr
        put(152, 2)
        put(192, 512)
        put(200, 7)
        put(208, 519)
        put(216, 256)
        precondition(call(UserFrame(x1: 128, x8: 27)) == .value(links))
        precondition(Interfaces.count(0) == 0 && Interfaces.poll(0, 5) == 4)
        precondition(get(512, 8) == 0x0002_0010_0000_0038 && get(520, 4) == 99)
        precondition(get(548, 4) == 0x306f6c) // lo0
        let nic = 512 + 56
        precondition(get(nic + 20, 4) == 2 && get(nic + 36, 7) == 0x3074_656e_7476)
        precondition(get(nic + 48, 4) == Network.interfaceMTU)
        precondition(get(nic + 64, 6) == Network.interfaceMAC.byteSwapped >> 16)
        precondition(get(nic + 84, 8) == 0x0002_0003_0000_0014) // NLMSG_DONE

        put(64, 0x0305_0016_0000_0018) // RTM_GETADDR
        precondition(call(UserFrame(x1: 64, x2: 24, x8: 4)) == .value(24))
        precondition(call(UserFrame(x1: 512, x2: 512, x8: 3)) == .value(144))
        precondition(get(528, 2) == 0x0802 && get(540, 4) == 0x0100_007f)
        precondition(get(nic + 16, 2) == 0x1802 && get(nic + 36, 4) == 0x0f02_000a)
        precondition(get(nic + 44, 4) == 0xff02_000a)

        precondition(call(send) == .error(22)) // nlmsg_len differs from datagram length
        put(64, 0x0305_0010_0000_0020) // RTM_NEWLINK, unsupported
        precondition(call(send) == .error(45))
        put(64, 0x0305_0012_0000_0028)
        let query = UserFrame(x1: 64, x2: 40, x8: 4)
        for n: UInt64 in [0, 3, 9, 65535] {
            put(96, 0x0003_0000 | n)
            precondition(call(query) == .error(22))
        }
        put(96, 0x0030_6f6c_0003_0008) // IFLA_IFNAME="lo0"
        precondition(call(query) == .value(40) && Interfaces.count(0) == 76)
        Interfaces.close(0)
        precondition(open(38, 3) == .value(0) && Interfaces.count(0) == 0)
        Interfaces.close(0)
        print("FreeBSD interface ioctl and route netlink tests passed")
    }
}
#endif
