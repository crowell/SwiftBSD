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
        UserSpace.page = [UInt8](repeating: 0, count: 4096)
        let put = UserSpace.put
        let get = UserSpace.get
        precondition(!Network.interfaceRunning)
        put(64, 0x306f6c)
        precondition(Interfaces.ioctl(0xc020_6920, 64) == .value(0) && get(80, 4) == 1)
        put(64, 0x3074_656e_7476)
        precondition(Interfaces.ioctl(0xc020_6920, 64) == .error(6))
        precondition(Network.initialize())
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
        routes()
        Interfaces.close(0)
        addressList()
        print("FreeBSD interface ioctl and route netlink tests passed")
    }

    static func addressList() {
        let put = UserSpace.put
        let get = UserSpace.get
        put(64, 0x11_0000_0004) // CTL_NET.PF_ROUTE
        put(72, 0)
        put(80, 5) // NET_RT_IFLISTL, all interfaces
        var query = UserFrame(x0: 64, x1: 6, x3: 128, x8: 202)
        precondition(Interfaces.sysctl(query) == .value(0) && get(128, 8) == 896)
        query.x2 = 512
        precondition(Interfaces.sysctl(query) == .value(0))
        let lo = 512, nic = lo + 232 + 208
        for start in [lo, nic] {
            precondition(get(start, 4) == 0x0e05_00e8) // RTM_IFINFO
            precondition(get(start + 16, 4) == 0x0018_00b0)
            precondition(get(start + 30, 2) == 152 && get(start + 32, 4) == Network.interfaceMTU)
            precondition(get(start + 177, 1) == 18) // AF_LINK
            precondition(get(start + 232 + 2, 2) == 0x0c05) // RTM_NEWADDR
            precondition(get(start + 232 + 12, 2) == get(start + 12, 2))
        }
        precondition(get(lo + 184, 3) == 0x306f6c)
        precondition(get(nic + 184, 6) == 0x3074_656e_7476)
        precondition(get(nic + 190, 6) == Network.interfaceMAC.byteSwapped >> 16)
        let ip = nic + 232 + 176
        precondition(get(ip + 4, 4) == 0x00ff_ffff && get(ip + 20, 4) == 0x0f02_000a)
        precondition(get(ip + 36, 4) == 0xff02_000a)
        put(128, 3)
        put(512, .max)
        precondition(Interfaces.sysctl(query) == .error(12) && get(515, 1) == 255)
        put(128, 896)
        put(80, 0x02_0000_0003) // original NET_RT_IFLIST encoding, vtnet0 only
        put(72, 0x12_0000_0000) // AF_LINK
        precondition(Interfaces.sysctl(query) == .value(0) && get(128, 8) == 224)
        precondition(get(512 + 12, 2) == 2 && get(512 + 168 + 8, 6) == 0x3074_656e_7476)
        query.x2 = 4090
        precondition(Interfaces.sysctl(query) == .error(14))
        put(72, 47 << 32)
        precondition(Interfaces.sysctl(query) == .error(22))
        put(80, 1) // NET_RT_DUMP belongs to a different handler
        precondition(Interfaces.sysctl(query) == nil)
    }

    static func routes() {
        let put = UserSpace.put
        let get = UserSpace.get
        func exchange(_ length: UInt64) -> ResultCode {
            let send = UserFrame(x1: 64, x2: length, x8: 133)
            let read = UserFrame(x1: 512, x2: 512, x8: 3)
            precondition(Interfaces.call(send, index: 0, nonblocking: true) == .value(length))
            return Interfaces.call(read, index: 0, nonblocking: true)
        }
        put(64, 0x0c05_0018_0000_003c) // RTM_NEWROUTE as issued by rc.d/routing
        put(72, 11)
        put(80, 0x0100_0400_0000_2002)
        put(88, 0)
        put(92, 0x0100_007f_0001_0008) // 127.0.0.1
        put(100, 0x000f_0008)
        put(108, 0x0000_0001_0004_0008) // lo0
        put(116, 0x0000_0805_000e_0008)
        precondition(exchange(60) == .value(36))
        precondition(get(512, 8) == 0x0100_0002_0000_0024 && get(520, 4) == 11)
        precondition(get(528, 4) == 17 && get(532, 8) == get(64, 8)) // EEXIST
        put(92, 0x0102_00c0_0001_0008) // no new routes allowed
        precondition(exchange(60) == .value(36) && get(528, 4) == 45)
        put(64, 0x0005_001a_0000_0024) // RTM_GETROUTE
        precondition(exchange(36) == .value(68) && get(528, 2) == 2)
        precondition(get(552, 4) == 2 && get(560, 4) == UInt32(NetworkAddress.router).byteSwapped)
        put(92, 0x0202_000a_0001_0008)
        precondition(exchange(36) == .value(60) && get(528, 2) == 0x1802)
        put(64, 0x0305_001a_0000_001c)
        put(80, 2)
        precondition(exchange(28) == .value(268) && get(512 + 248 + 4, 2) == 3)
        put(64, 0x0005_001a_0000_0024)
        put(92, 0x0001_0004) // short RTA_DST
        let bad = UserFrame(x1: 64, x2: 36, x8: 133)
        precondition(Interfaces.call(bad, index: 0, nonblocking: true) == .error(22))
        precondition(Interfaces.count(0) == 0)
    }
}
#endif
