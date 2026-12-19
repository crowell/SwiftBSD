// The actual packet decoders, timers and socket ABI run with a memory-backed
// driver and one page of mock user memory. Only the guest uses the live NIC.
struct UserFrame {
    var x6: UInt64 = 0, x15: UInt64 = 0
    var x0: UInt64 = 0, x1: UInt64 = 0, x2: UInt64 = 0
    var x3: UInt64 = 0, x4: UInt64 = 0, x5: UInt64 = 0, x8: UInt64 = 0
}
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }
func cpu_random() -> UInt64 { 0xffff_fffe }
enum SystemInfo {
    static let frequency: UInt64 = 1000
    static let monotonicTicks: UInt64 = 1
    static var realtime: (seconds: UInt64, nanos: UInt64)? = (123, 456_789)
}
enum UserSpace {
    static var page = [UInt8](repeating: 0, count: 4096)
    static func read<T>(_ va: UInt64, _ n: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard va > 0, va < 4096, n <= 4096 - va else { return nil }
        return body(page.span.extracting(Int(va)..<Int(va + n)))
    }
    static func write(_ va: UInt64, _ n: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard va > 0, va < 4096, n <= 4096 - va else { return false }
        let range = Int(va)..<Int(va + n)
        var bytes = Array(page[range])
        var span = bytes.mutableSpan
        body(&span)
        page.replaceSubrange(range, with: bytes)
        return true
    }
    static func put(_ va: Int, _ value: UInt64) {
        for i in 0..<8 { page[va + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
    static func get(_ va: Int, _ n: Int = 8) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<n { value |= UInt64(page[va + i]) << (i * 8) }
        return value
    }
}

struct NetworkDriver {
    let mac: UInt64 = 0x5254_0012_3456
    var online = false
    var input: NetworkFrame?
    var queued: [NetworkFrame] = []
    var replenishments = 0
    mutating func replenish() { replenishments += 1 }
    var output: [NetworkFrame] = []
    mutating func start() -> Bool { online = true; return true }
    mutating func receive(_ packet: inout NetworkFrame) -> Bool {
        if let next = input {
            packet = next
            input = nil
        } else {
            guard !queued.isEmpty else { return false }
            packet = queued.removeFirst()
        }
        return true
    }
    mutating func transmit(_ packet: NetworkFrame) -> Bool {
        output.append(packet)
        return true
    }
}

@main
struct NetworkTests {
    static let routerMAC: UInt64 = 0x5255_0a00_0202
    static let guest = NetworkAddress.guest
    static let router = NetworkAddress.router

    static func main() {
        frames()
        dhcp()
        capacity()
        datagrams()
        tcp()
        tcpOptions()
        reassembly()
        batchLoss()
        stalledTCP()
        sctp()
        timeout()
        interfacePolicy()
        loopback()
        isolatedLoopback()
        #if INTERFACES
        InterfacesTests.run()
        #endif
        print("IPv4, IPv6 loopback, ICMP, UDP, TCP, local SCTP and FreeBSD socket tests passed")
    }

    static func dhcp() {
        let client = NetworkDHCP(mac: NetworkDriver().mac, transaction: 0xaabb_ccdd)
        let lease = NetworkDHCP.Lease(address: 0xc0a8_4117, server: 0xc0a8_4001,
                                     mask: 0xffff_fe00, router: 0xc0a8_4001, dns: 0xc0a8_4035)
        let boot = NetworkFrame.transport + 8
        let options = boot + 240
        for offer in [nil, lease] {
            var packet = client.request(offer)
            precondition(packet.validateIPv4() == NetworkFrame.transport)
            precondition(packet.get(0, 6) == 0xffff_ffff_ffff && packet.get(6, 6) == client.mac)
            precondition(packet.get(26, 4) == 0 && packet.get(30, 4) == 0xffff_ffff)
            precondition(packet.get(34) == 68 && packet.get(36) == 67)
            precondition(packet.get(boot, 4) == 0x0101_0600 && packet.get(boot + 4, 4) == client.transaction)
            precondition(packet.get(boot + 10) == 0x8000 && packet.get(boot + 28, 6) == client.mac)
            precondition(packet.get(boot + 236, 4) == 0x6382_5363)
            precondition(packet.get(options, 3) == (offer == nil ? 0x350101 : 0x350103))
            if offer != nil {
                precondition(packet.get(options + 12) == 0x3204 && packet.get(options + 14, 4) == lease.address)
                precondition(packet.get(options + 18) == 0x3604 && packet.get(options + 20, 4) == lease.server)
            }
        }
        func response(_ message: UInt8, short: Bool = false) -> NetworkFrame {
            var f = NetworkFrame()
            f.ethernet(from: 0x0211_2233_4455, to: client.mac)
            f.put(34, 67)
            f.put(36, 68)
            f.put(boot, 0x0201_0600, 4)
            f.put(boot + 4, UInt64(client.transaction), 4)
            f.put(boot + 16, lease.address, 4)
            f.put(boot + 28, client.mac, 6)
            f.put(boot + 236, 0x6382_5363, 4)
            // Pad, message, server, lease, mask, two routers, two resolvers.
            var values: [UInt8] = [0, 53, 1, message, 54, 4, 192, 168, 64, 1, 51, 4, 0, 0, 14, 0]
            if !short {
                values += [1, 4, 255, 255, 254, 0, 3, 8, 192, 168, 64, 1, 192, 168, 64, 2,
                           6, 8, 192, 168, 64, 53, 192, 168, 64, 54, 99, 1, 42]
            }
            values += [255, 0, 0, 0]
            for i in values.indices { f.bytes[options + i] = values[i] }
            f.count = options + values.count
            f.put(38, UInt64(f.count - 34))
            f.finish(from: lease.server, to: message == 5 ? lease.address : 0xffff_ffff, proto: 17)
            return f
        }
        var offer = response(2)
        var ack = response(5, short: true)
        precondition(client.reply(&offer, offer: nil) == lease)
        precondition(client.reply(&ack, offer: lease) == lease)
        precondition(client.reply(&ack, offer: nil) == nil && client.reply(&offer, offer: lease) == nil)
        for cutoff in 0..<(offer.count - 3) {
            var f = offer
            f.count = cutoff
            if cutoff >= boot {
                f.put(38, UInt64(cutoff - 34))
                f.finish(from: lease.server, to: 0xffff_ffff, proto: 17)
            }
            precondition(client.reply(&f, offer: nil) == nil)
        }
        // Mismatched identifiers, missing fields, zero lease, noncontiguous
        // mask, off-link gateway, malformed length and duplicate server.
        for (i, value) in [(34, 1), (boot + 4, 0), (boot + 28, 0), (boot + 236, 0),
                           (options + 3, 5), (options + 4, 90), (options + 5, 255),
                           (options + 10, 54), (options + 14, 0), (options + 21, 1), (options + 26, 62),
                           (options + 33, 7), (options + 34, 127), (options + 43, 255)] {
            var f = offer
            f.bytes[i] = UInt8(value)
            f.finish(from: lease.server, to: 0xffff_ffff, proto: 17)
            precondition(client.reply(&f, offer: nil) == nil)
        }
        var bad = ack
        bad.bytes[options + 9] = 2
        bad.finish(from: lease.server, to: lease.address, proto: 17)
        precondition(client.reply(&bad, offer: lease) == nil)
        var nic = NetworkDriver()
        precondition(nic.start())
        nic.queued = [ack, offer, bad, ack]
        precondition(client.acquire(&nic, clock: { 0 }) == lease)
        precondition(nic.output.count == 2 && nic.replenishments == 4)

        var silent = NetworkDriver()
        precondition(silent.start())
        var ticks: UInt64 = 0
        precondition(client.acquire(&silent, clock: { ticks += 1_000_000_000; return ticks }) == nil)
        precondition(silent.output.count == 4 && silent.output.last?.get(12) == 0x0806)
        var arp = NetworkFrame()
        arp.arp(routerMAC, to: guest, replyTo: client.mac)
        arp.put(28, router, 4)
        precondition(client.gatewayReply(arp))
        arp.put(28, lease.router, 4)
        precondition(!client.gatewayReply(arp))
    }

    static func capacity() {
        var net = NetworkStack()
        precondition(net.driver.start())
        let count = net.sockets.count
        #if XFCE && PACKAGES
        precondition(count >= 32 && net.sockets[0].bytes.count >= 32768)
        #endif
        for i in 0..<count {
            precondition(net.open(type: 2, protocolNumber: 0, uid: 0) == .value(UInt64(i)))
        }
        precondition(net.open(type: 1, protocolNumber: 0, uid: 0) == .error(55))
        // Exercise service and receive at the highest slot, with all other
        // endpoints closed. Reopen the slot after a close with pending I/O.
        let last = count - 1
        for i in 0..<last { net.release(i) }
        UserSpace.put(16, 0x0100_007f_394a_0210)
        let bind = UserFrame(x1: 16, x2: 16, x8: 104)
        precondition(net.call(bind, index: last, nonblocking: true) == .value(0))
        let send = UserFrame(x1: 64, x2: 8, x4: 16, x5: 16, x8: 133)
        UserSpace.put(64, 0x1234_5678_9abc_def0)
        net.sockets[last].head = net.sockets[last].bytes.count - 3
        precondition(net.call(send, index: last, nonblocking: true) == .value(8))
        precondition(net.service(now: 1) && net.sockets[last].available == 8)
        let read = UserFrame(x1: 96, x2: 8, x8: 3)
        precondition(net.call(read, index: last, nonblocking: true) == .value(8))
        precondition(UserSpace.get(96) == UserSpace.get(64))
        precondition(net.call(send, index: last, nonblocking: true) == .value(8))
        net.release(last)
        for i in 0..<last {
            precondition(net.open(type: 1, protocolNumber: 0, uid: 0) == .value(UInt64(i)))
        }
        precondition(net.open(type: 1, protocolNumber: 0, uid: 0) == .error(55))
        precondition(net.service(now: 2))
        precondition(net.open(type: 1, protocolNumber: 0, uid: 0) == .value(UInt64(last)))
        precondition(net.sockets[last].available == 0)
    }

    static func frames() {
        var wire = NetworkFrame()
        wire.count = 45
        wire.put(34, 53)
        wire.put(36, 9876)
        wire.put(38, 11)
        wire.put(42, 0x010203, 3)
        wire.finish(from: router, to: guest, proto: 17)
        let packet = wire
        wire.count = 60
        precondition(wire.validateIPv4() == 34 && wire.count == 45)
        for size in 0..<45 {
            wire = packet
            wire.count = size
            precondition(wire.validateIPv4() == nil)
        }
        for byte in 14..<45 {
            wire = packet
            wire.bytes[byte] ^= 1
            precondition(wire.validateIPv4() == nil)
        }
        wire = packet
        wire.put(40, 0)  // IPv4 UDP permits an absent checksum
        precondition(wire.validateIPv4() == 34)
        wire.put(38, 12)
        precondition(wire.validateIPv4() == nil)
        wire = packet
        wire.put(20, 0x2000)
        wire.put(24, 0)
        wire.put(24, wire.checksum(14, 34))
        precondition(wire.validateIPv4() == nil) // valid header, fragmented
        wire = packet
        wire.count = 54
        wire.bytes[46] = 0x60
        wire.finish(from: guest, to: router, proto: 6)
        precondition(wire.validateIPv4() == nil) // incomplete TCP options
    }

    static func sctp() {
        var net = NetworkStack()
        func call(_ i: Int, _ frame: UserFrame) -> ResultCode {
            net.call(frame, index: i, nonblocking: true)
        }
        let put = UserSpace.put
        precondition(net.open(type: 5, protocolNumber: 132, uid: 42) == .value(0))
        precondition(net.open(type: 5, protocolNumber: 132, uid: 42) == .value(1))
        put(16, 0x0100_007f_1027_0210) // 127.0.0.1:10000
        put(24, 0)
        precondition(call(0, UserFrame(x1: 16, x2: 16, x8: 104)) == .value(0))
        precondition(call(0, UserFrame(x1: 4, x8: 106)) == .value(0))
        let send = UserFrame(x1: 96, x2: 8, x3: 16, x4: 16, x8: 472)
        var invalid = send
        invalid.x5 = .max
        precondition(call(1, invalid) == .error(14))
        invalid = send
        invalid.x1 = .max
        precondition(call(1, invalid) == .error(14))
        invalid = send
        invalid.x2 = 4097
        precondition(call(1, invalid) == .error(40))
        invalid = send
        invalid.x3 = 32
        put(32, 0x0202_000a_1027_0210) // wire destination is unsupported
        precondition(call(1, invalid) == .error(45))
        MACInterface.active = MACInterface(loopback: 0)
        precondition(call(1, send) == .error(1))
        MACInterface.active = nil
        precondition(net.sctp.nextID == 3 && net.sctp.first(0) == nil)
        for i in 0..<16 {
            put(96, UInt64(i + 1))
            precondition(call(1, send) == .value(8))
        }
        precondition(call(1, send) == .error(35))
        precondition(net.sctp.poll(0, 5, eof: false) == 1)
        put(48, 160)
        put(56, 8)
        var receive = UserFrame(x1: 48, x2: 1, x5: .max, x8: 474)
        precondition(call(0, receive) == .error(14) && net.sctp.available(0) == 8)
        receive.x5 = 256
        precondition(call(0, receive) == .value(8) && UserSpace.get(160) == 1)
        precondition(net.sctp.poll(0, 5, eof: false) == 5)
        let id = UserSpace.get(256 + 28, 4)
        precondition(call(0, UserFrame(x1: id, x8: 471)) == .value(2))
        precondition(net.sctp.first(0) == nil)
        net.release(0)
        // Fill the first freed slot. It must be the last record delivered.
        put(96, 17)
        precondition(call(1, send) == .value(8))
        net.release(1)
        for i in 2...17 {
            precondition(call(2, receive) == .value(8) && UserSpace.get(160) == UInt64(i))
            precondition(UserSpace.get(256 + 2, 2) == UInt64(i - 1))
        }
        precondition(call(2, receive) == .value(0))
        net.release(2)
        precondition(net.open(type: 5, protocolNumber: 132, uid: 42) == .value(0))
        precondition(call(0, UserFrame(x1: id, x8: 471)) == .error(2))
        net.release(0)
    }

    static func datagrams() {
        var net = NetworkStack()
        func call(_ i: Int, _ frame: UserFrame) -> ResultCode {
            net.call(frame, index: i, nonblocking: false)
        }
        precondition(net.open(type: 2, protocolNumber: 0, uid: 0) == .value(0))
        UserSpace.put(16, 0x0202_000a_3500_0210)
        precondition(call(0, UserFrame(x1: 64, x2: 8, x4: 16, x5: 16, x8: 133)) == .error(50))
        net.release(0)
        precondition(net.driver.start())
        precondition(net.open(type: 3, protocolNumber: 1, uid: 1) == .error(1))
        precondition(net.open(type: 2, protocolNumber: 17, uid: 0) == .value(0))
        precondition(net.open(type: 2, protocolNumber: 0, uid: 1) == .value(1))
        let put = UserSpace.put
        let bind = UserFrame(x1: 16, x2: 16, x8: 104)
        put(16, 0x0100_007f_3500_0210) // 127.0.0.1:53
        precondition(call(1, bind) == .error(13))
        precondition(call(0, bind) == .value(0))
        put(64, 0x6162_6364_6566_6768)
        var send = UserFrame(x1: 64, x2: 8, x4: 16, x5: 16, x8: 133)
        precondition(call(1, send) == .value(8))
        precondition(call(1, send) == .error(35))
        precondition(net.service(now: 100))
        precondition(net.driver.output.isEmpty && net.sockets[0].poll(5) == 5)
        var read = UserFrame(x1: .max, x2: 3, x3: 2, x4: 120, x5: 112, x8: 29)
        put(112, 16)
        precondition(call(0, read) == .error(14) && net.sockets[0].available == 8)
        read.x1 = 100
        precondition(call(0, read) == .value(3) && UserSpace.get(100, 3) == 0x666768)
        precondition(UserSpace.get(112) == 16 && UserSpace.get(124, 4) == 0x0100_007f)
        precondition(net.sockets[0].available == 8) // MSG_PEEK
        read.x3 = 0
        precondition(call(0, read) == .value(3) && call(0, read) == .error(35))
        send.x2 = 1473
        precondition(call(1, send) == .value(1473))
        read.x3 = 0x12
        precondition(call(0, read) == .value(1473) && net.sockets[0].available == 1473)
        read.x3 = 0x10
        precondition(call(0, read) == .value(1473) && !net.sockets[0].readable)
        read.x3 = 0
        put(16, 0x0202_000a_3500_0210)
        precondition(call(1, send) == .error(40))
        put(16, 0x0100_007f_3500_0210)
        send.x2 = .max
        precondition(call(1, send) == .error(22))
        send.x2 = 0
        precondition(call(1, send) == .value(0) && net.service(now: 101))
        precondition(net.sockets[0].poll(1) == 1 && call(0, read) == .value(0))

        // Raw ICMP loopback, timestamped recvmsg and scatter/gather.
        precondition(net.open(type: 3, protocolNumber: 1, uid: 0) == .value(2))
        put(64, 8)
        send.x2 = 8
        precondition(call(2, send) == .value(8) && net.service(now: 1_000_000_123))
        var option = UserFrame(x1: 0xffff, x2: 0x400, x3: 144, x4: 4, x8: 105)
        put(144, 1)
        precondition(call(2, option) == .value(0))
        option.x2 = 0x1017
        put(144, 3)
        precondition(call(2, option) == .value(0))
        let message = UserFrame(x1: 200, x8: 27)
        put(216, 300)
        put(224, 1025)
        precondition(call(2, message) == .error(40))
        put(224, 2)
        put(232, 400)
        put(240, 32)
        put(300, 512)
        put(308, 20)
        put(316, 600)
        put(324, 4)
        precondition(call(2, message) == .value(24))
        precondition(UserSpace.get(512, 1) == 0x45 && UserSpace.get(600, 2) == 0)
        precondition(UserSpace.get(244, 4) == 0x10 && UserSpace.get(240, 4) == 32)
        precondition(UserSpace.get(408) == 6 && UserSpace.get(416) == 1 && UserSpace.get(424) == 123)
        put(144, 0)
        precondition(call(2, option) == .value(0))
        precondition(call(2, send) == .value(8) && net.service(now: 1_000_000_234))
        SystemInfo.realtime = (0, 0)
        precondition(call(2, message) == .value(24))
        precondition(UserSpace.get(408) == 2 && UserSpace.get(416) == 123 && UserSpace.get(424) == 456)
        for i in 0...2 { net.release(i) }
        precondition(net.open(type: 2, protocolNumber: 0, uid: 1) == .value(0))
    }

    static func connect(_ net: inout NetworkStack, nonblocking: Bool) {
        precondition(net.driver.start())
        precondition(net.open(type: 1, protocolNumber: 6, uid: 1) == .value(0))
        UserSpace.put(16, 0x0202_000a_5000_0210) // 10.0.2.2:80
        let request = UserFrame(x1: 16, x2: 16, x8: 98)
        precondition(net.call(request, index: 0, nonblocking: nonblocking) == .error(nonblocking ? 36 : 35))
        precondition(net.call(request, index: 0, nonblocking: nonblocking) == .error(nonblocking ? 37 : 35))
        _ = net.service(now: 1)
        precondition(net.driver.output.count == 1)
        let arp = net.driver.output[0]
        precondition(arp.get(12) == 0x0806 && arp.get(20) == 1 && arp.get(38, 4) == router)
    }

    static func tcp() {
        var net = NetworkStack()
        connect(&net, nonblocking: false)
        var arp = NetworkFrame()
        arp.arp(routerMAC, to: guest, replyTo: net.driver.mac)
        arp.put(28, router, 4)
        net.driver.input = arp
        precondition(net.service(now: 2))
        precondition(net.driver.output.count == 2)
        var syn = net.driver.output[1]
        precondition(syn.get(0, 6) == routerMAC && syn.validateIPv4() == 34 && syn.bytes[47] == 2)

        var peer = NetworkSocket()
        peer.local = NetworkAddress(ip: router, port: 80)
        peer.peer = NetworkAddress(ip: guest, port: syn.get(34))
        peer.sendNext = 10
        peer.receiveNext = .max
        var packet = NetworkFrame()
        packet.ethernet(from: routerMAC, to: net.driver.mac)
        peer.segment(&packet, flags: 0x12)
        packet.put(54, 0x0200) // malformed MSS option cannot advance the handshake
        packet.finish(from: router, to: guest, proto: 6)
        net.driver.input = packet
        precondition(net.service(now: 3) && net.sockets[0].tcp == .connecting)
        packet.put(54, 0x0204_0200, 4)
        packet.finish(from: router, to: guest, proto: 6)
        net.driver.input = packet
        precondition(net.service(now: 3) && net.sockets[0].maximumPayload == 512)
        precondition(net.call(UserFrame(x1: 16, x2: 16, x8: 98), index: 0, nonblocking: false) == .value(0))
        precondition(net.sockets[0].poll(5) == 4)
        let write = UserFrame(x1: 64, x2: 8, x8: 4)
        precondition(net.call(write, index: 0, nonblocking: false) == .value(8))
        _ = net.service(now: 4)
        precondition(net.sockets[0].poll(5) == 4 && net.sockets[0].sendNext == 7)
        let sent = net.driver.output.count
        _ = net.service(now: 500_000_003)
        precondition(net.driver.output.count == sent)
        _ = net.service(now: 500_000_004)
        precondition(net.driver.output.count == sent + 1 && net.sockets[0].sendNext == 7)
        peer.sendNext = 11
        peer.receiveNext = 7
        packet.put(54, 0x1234)
        peer.segment(&packet, flags: 0x19, length: 2)
        net.driver.input = packet
        precondition(net.service(now: 500_000_005))
        net.driver.input = packet // duplicate data must not be delivered twice
        precondition(net.service(now: 500_000_006))
        let read = UserFrame(x1: 64, x2: 8, x8: 3)
        precondition(net.call(read, index: 0, nonblocking: false) == .value(2))
        precondition(UserSpace.get(64, 2) == 0x3412)
        precondition(net.call(read, index: 0, nonblocking: false) == .value(0))
        net.release(0)
        _ = net.service(now: 500_000_007)
        precondition(net.driver.output.last?.bytes[47] == 0x11)
    }

    // Handshake with a memory-backed router. Exercise sequence wrap,
    // delayed and cumulative ACKs, short writes and keepalive timers.
    static func tcpOptions() {
        var net = NetworkStack()
        connect(&net, nonblocking: true)
        var arp = NetworkFrame()
        arp.arp(routerMAC, to: guest, replyTo: net.driver.mac)
        arp.put(28, router, 4)
        net.driver.input = arp
        precondition(net.service(now: 2))
        var peer = NetworkSocket()
        peer.local = NetworkAddress(ip: router, port: 80)
        peer.peer = NetworkAddress(ip: guest, port: net.driver.output[1].get(34))
        peer.sendNext = 10
        func ack(_ next: UInt32, _ now: UInt64, syn: Bool = false) {
            var packet = NetworkFrame()
            packet.ethernet(from: routerMAC, to: net.driver.mac)
            peer.receiveNext = next
            peer.segment(&packet, flags: syn ? 0x12 : 0x10)
            net.driver.input = packet
            precondition(net.service(now: now))
        }
        func option(_ name: UInt64, _ value: UInt64) {
            UserSpace.put(192, value)
            let r = UserFrame(x1: 6, x2: name, x3: 192, x4: 4, x8: 105)
            precondition(net.call(r, index: 0, nonblocking: true) == .value(0))
        }
        func write(_ count: UInt64) {
            let r = UserFrame(x1: 512, x2: count, x8: 4)
            precondition(net.call(r, index: 0, nonblocking: true) == .value(count))
        }
        ack(.max, 3, syn: true)
        peer.sendNext = 11
        let start = net.driver.output.count
        UserSpace.put(512, 0x00_cc_bb_aa)
        write(3)
        _ = net.service(now: 4)
        write(2)
        _ = net.service(now: 5)
        precondition(net.driver.output.count == start + 1 && net.sockets[0].sendNext == 2)
        // Enabling NODELAY permits another short segment before ACK.
        option(1, 1)
        _ = net.service(now: 6)
        precondition(net.driver.output.count == start + 2 && net.sockets[0].sendNext == 4)
        precondition(net.sockets[0].poll(4) == 0)
        ack(2, 7)
        precondition(net.sockets[0].poll(4) == 4 && net.sockets[0].sendNext == 4)
        _ = net.service(now: 500_000_010)
        var retry = net.driver.output.last!
        precondition(retry.validateIPv4() == 34 && retry.get(38, 4) == 2 && retry.get(54) == 0xaabb)
        ack(4, 500_000_011)
        precondition(net.sockets[0].drained)
        let before = net.driver.output.count
        option(4, 1)
        write(3)
        let bad = UserFrame(x1: 4095, x2: 2, x8: 4)
        precondition(net.call(bad, index: 0, nonblocking: true) == .error(14))
        write(2)
        _ = net.service(now: 500_000_012)
        precondition(net.driver.output.count == before)
        option(4, 0)
        _ = net.service(now: 500_000_013)
        let together = net.driver.output.last!
        precondition(together.count == 59 && together.get(54, 5) == 0xaabbccaabb)
        write(3)
        _ = net.service(now: 500_000_014)
        precondition(net.driver.output.count == before + 2)
        ack(12, 500_000_015)
        precondition(net.sockets[0].drained)
        option(4, 1)
        write(1460)
        _ = net.service(now: 500_000_016)
        precondition(net.driver.output.last?.count == 1514)
        option(256, 2)
        option(512, 1)
        option(1024, 2)
        let tick: UInt64 = 1_000_000_000
        ack(1472, tick)
        let sent = net.driver.output.count
        _ = net.service(now: 3 * tick - 1)
        precondition(net.driver.output.count == sent)
        _ = net.service(now: 3 * tick)
        var probe = net.driver.output.last!
        precondition(probe.validateIPv4() == 34 && probe.count == 54 && probe.bytes[47] == 16)
        precondition(probe.get(38, 4) == 1471 && net.sockets[0].sendNext == 1472)
        ack(1472, 4 * tick)
        _ = net.service(now: 5 * tick)
        precondition(net.driver.output.count == sent + 1)
        _ = net.service(now: 6 * tick)
        _ = net.service(now: 7 * tick)
        precondition(net.driver.output.count == sent + 3 && net.sockets[0].error == 0)
        precondition(net.service(now: 8 * tick) && net.sockets[0].error == 60)
    }

    static func reassembly() {
        var incoming = NetworkSocket()
        incoming.proto = 6
        incoming.tcp = .connected
        incoming.head = incoming.bytes.count - 4
        incoming.receiveNext = .max - 5
        let initial = incoming.receiveNext
        var peer = NetworkSocket()
        func deliver(_ range: Range<Int>, fill: UInt8? = nil, fin: Bool = false, ack: UInt32 = 0) {
            var frame = NetworkFrame()
            peer.sendNext = initial &+ UInt32(range.lowerBound)
            peer.receiveNext = ack
            for i in range {
                frame.bytes[54 + i - range.lowerBound] = fill ?? UInt8(truncatingIfNeeded: i)
            }
            peer.segment(&frame, flags: fin ? 0x11 : 0x10, length: range.count)
            incoming.receiveTCP(frame, at: 34)
        }
        // Reject data beyond the advertised window and ACKs past SND.NXT.
        let size = incoming.bytes.count
        deliver(size..<(size + 1), fin: true)
        deliver(4..<8, fill: 99, ack: 1)
        deliver(8..<15)
        deliver(10..<14, fill: 99)
        deliver(20..<20, fin: true)
        precondition(incoming.poll(0x4001) == 0 && incoming.receiveNext == initial)
        deliver(0..<3)
        incoming.consume(2)
        deliver(15..<20)
        precondition(incoming.available == 1 && !incoming.eof)
        // Retransmitted prefix straddles RCV.NXT and two different wraps.
        deliver(2..<10)
        precondition(incoming.finReceived && incoming.receiveNext == initial &+ 21)
        precondition(incoming.available == 18 && incoming.poll(0x4001) == 0x4001)
        for i in 2..<20 { precondition(incoming.bytes[(incoming.head + i - 2) % size] == i) }
        incoming.consume(18)
        deliver(20..<25)
        precondition(incoming.available == 0 && incoming.receiveNext == initial &+ 21)

        // Clip a partially acceptable segment. After a window update only
        // the newly accepted suffix of a retransmission may be appended.
        incoming = NetworkSocket()
        incoming.proto = 6
        incoming.tcp = .connected
        incoming.receiveNext = initial
        incoming.used = size - 4
        deliver(2..<10, fin: true)
        deliver(0..<3)
        precondition(incoming.used == size && incoming.receiveNext == initial &+ 4 && !incoming.eof)
        incoming.consume(size - 4)
        deliver(2..<10, fin: true)
        precondition(incoming.available == 10 && incoming.receiveNext == initial &+ 11 && incoming.eof)
        for i in 0..<10 { precondition(incoming.bytes[(incoming.head + i) % size] == i) }
    }

    static func batchLoss() {
        var net = NetworkStack()
        connect(&net, nonblocking: true)
        var arp = NetworkFrame()
        arp.arp(routerMAC, to: guest, replyTo: net.driver.mac)
        arp.put(28, router, 4)
        net.driver.input = arp
        precondition(net.service(now: 2))
        var peer = NetworkSocket()
        peer.local = NetworkAddress(ip: router, port: 80)
        peer.peer = NetworkAddress(ip: guest, port: net.driver.output[1].get(34))
        peer.receiveNext = .max
        func queue(_ n: Int) {
            var frame = NetworkFrame()
            frame.ethernet(from: routerMAC, to: net.driver.mac)
            peer.sendNext = n < 0 ? 10 : 11 + UInt32(n * 501)
            if n >= 0 {
                for i in 0..<501 { frame.bytes[54 + i] = UInt8(n) }
            }
            peer.segment(&frame, flags: n < 0 ? 0x12 : 0x10, length: n < 0 ? 0 : 501)
            net.driver.queued.append(frame)
        }
        queue(-1)
        precondition(net.service(now: 3))
        let count = net.driver.output.count
        let notifications = net.driver.replenishments
        // One lost segment, a full RX pass, then its retransmission.
        for i in (1...16).reversed() { queue(i) }
        queue(0)
        precondition(net.service(now: 4))
        precondition(net.driver.queued.count == 1 && net.driver.replenishments == notifications + 1)
        precondition(net.sockets[0].available == 0 && net.driver.output.count == count + 4)
        for var ack in net.driver.output.suffix(4) {
            precondition(ack.validateIPv4() == 34 && ack.get(42, 4) == 11 && ack.bytes[47] == 0x10)
        }
        precondition(net.service(now: 5))
        precondition(net.driver.replenishments == notifications + 2 && net.driver.output.count == count + 5)
        precondition(net.sockets[0].available == 17 * 501 && net.driver.output.last?.get(42, 4) == 11 + 17 * 501)
        for i in 0..<(17 * 501) { precondition(net.sockets[0].bytes[i] == i / 501) }

        // Discarding readable input must leave the next ring position
        // intact so shutdown(SHUT_RD) can still acknowledge future data.
        queue(18)
        precondition(net.service(now: 6))
        precondition(net.call(UserFrame(x1: 0, x8: 134), index: 0, nonblocking: true) == .value(0))
        queue(17)
        precondition(net.service(now: 7))
        precondition(net.sockets[0].available == 0 && net.sockets[0].receiveNext == 11 + 19 * 501)
    }

    static func stalledTCP() {
        var net = NetworkStack()
        precondition(net.driver.start())
        precondition(net.open(type: 1, protocolNumber: 6, uid: 0) == .value(0))
        net.sockets[0].tcp = .connected
        net.sockets[0].peer = NetworkAddress(ip: router, port: 80)
        net.sockets[0].window = 4096
        net.sockets[0].options.noPush = true
        let r = UserFrame(x1: 64, x2: 8, x8: 4)
        precondition(net.call(r, index: 0, nonblocking: true) == .value(8))
        // A peer closes its receive window after we have accepted bytes.
        precondition(net.sockets[0].acknowledge(0, window: 0))
        net.release(0)
        _ = net.service(now: 1)
        precondition(net.sockets[0].proto == 6)
        _ = net.service(now: 1_000_000_001)
        precondition(net.driver.output.last?.get(12) == 0x0806)
        _ = net.service(now: 1_250_000_001)
        precondition(net.sockets[0].keepSent == 1)
        precondition(net.sockets[0].acknowledge(0, window: 0))
        _ = net.service(now: 10_000_000_001)
        precondition(net.sockets[0].proto == 0)
    }

    static func interfacePolicy() {
        var net = NetworkStack()
        defer { MACInterface.active = nil }
        precondition(net.driver.start())
        precondition(net.open(type: 2, protocolNumber: 17, uid: 0) == .value(0))
        precondition(net.bind(0, NetworkAddress(ip: guest, port: 9876)) == nil)
        // Activate after userspace submitted a packet, before address
        // resolution. No queued payload or ARP request can reach the NIC.
        UserSpace.put(16, 0x0202_000a_5000_0210)
        let send = UserFrame(x1: 64, x2: 1, x4: 16, x5: 16, x8: 133)
        precondition(net.call(send, index: 0, nonblocking: true) == .value(1))
        MACInterface.active = MACInterface()
        precondition(net.service(now: 1) && net.sockets[0].outgoing.count == 0)
        precondition(net.driver.output.isEmpty && net.sockets[0].error == 1)
        precondition(net.call(send, index: 0, nonblocking: true) == .error(1))
        precondition(net.call(send, index: 0, nonblocking: true) == .error(1))

        var packet = NetworkFrame()
        packet.count = 43
        packet.put(34, 53)
        packet.put(36, 9876)
        packet.put(38, 9)
        packet.bytes[42] = 100
        packet.finish(from: router, to: guest, proto: 17)
        packet.ethernet(from: routerMAC, to: net.driver.mac)
        net.driver.input = packet
        _ = net.service(now: 2)
        precondition(net.driver.input == nil && net.sockets[0].available == 0)
        precondition(net.driver.replenishments == 1)
        MACInterface.active?.other = 1
        net.driver.input = packet
        precondition(net.service(now: 3) && net.sockets[0].available == 1)
    }

    static func isolatedLoopback() {
        var net = NetworkStack()
        func call(_ index: Int, _ frame: UserFrame) -> ResultCode {
            net.call(frame, index: index, nonblocking: true)
        }
        for i in 0..<3 {
            precondition(net.open(type: 2, protocolNumber: 0, uid: 1, ipv6: i > 0) == .value(UInt64(i)))
        }
        let put = UserSpace.put
        // Bind the same port in each namespace. Only ::1 receives the message.
        put(16, 0x0100_007f_394a_0210)
        put(32, 0x394a_1c1c)
        put(40, 0)
        put(48, 1 << 56)
        put(56, 0)
        precondition(call(0, UserFrame(x1: 16, x2: 16, x8: 104)) == .value(0))
        precondition(call(1, UserFrame(x1: 32, x2: 28, x8: 104)) == .value(0))
        put(64, 0xabc)
        let send = UserFrame(x1: 64, x2: 8, x4: 32, x5: 28, x8: 133)
        put(40, 1)
        precondition(call(2, send) == .error(51))
        put(40, 0)
        MACInterface.active = MACInterface(loopback: 0)
        precondition(call(2, send) == .error(1))
        MACInterface.active = nil
        var bad = send
        bad.x1 = 4095
        precondition(call(2, bad) == .error(14) && !net.sockets[1].readable)
        precondition(call(2, send) == .value(8) && !net.sockets[0].readable)
        precondition(call(1, UserFrame(x3: 0x12, x8: 29)) == .value(8))
        // Truncated recvmsg copies exactly the iovec length, returns the
        // original length, reports MSG_TRUNC and supplies sockaddr_in6.
        put(80, 160)
        put(88, 28)
        put(96, 128)
        put(104, 1)
        put(112, 0)
        put(120, 0)
        put(128, 144)
        put(136, 2)
        put(144, .max)
        precondition(call(1, UserFrame(x1: 80, x2: 0x10, x8: 27)) == .value(8))
        precondition(UserSpace.get(144, 4) == 0xffff_0abc && UserSpace.get(124, 4) == 0x10)
        precondition(UserSpace.get(160, 2) == 0x1c1c && UserSpace.get(176) == 1 << 56)
        precondition(UserSpace.get(162, 2) == UInt16(net.sockets[2].local.port).byteSwapped)
        precondition(!net.sockets[1].readable && net.driver.output.isEmpty)
        // Unprivileged sockets cannot implicitly select a reserved port.
        precondition(net.open(type: 1, protocolNumber: 6, uid: 1) == .value(3))
        put(192, 2)
        precondition(call(3, UserFrame(x1: 0, x2: 19, x3: 192, x4: 4, x8: 105)) == .value(0))
        precondition(call(3, UserFrame(x1: 16, x2: 16, x8: 98)) == .error(13))
    }

    static func loopback() {
        var net = NetworkStack()
        precondition(net.driver.start())
        func socket() -> Int {
            guard case .value(let i) = net.open(type: 1, protocolNumber: 0, uid: 100) else {
                fatalError("No stream slot")
            }
            return Int(i)
        }
        func call(_ index: Int, _ frame: UserFrame) -> ResultCode {
            net.call(frame, index: index, nonblocking: true)
        }
        let listener = socket()
        let first = socket()
        let second = socket()
        let bind = UserFrame(x1: 16, x2: 16, x8: 104)
        let listen = UserFrame(x1: 1, x8: 106)
        let connect = UserFrame(x1: 16, x2: 16, x8: 98)
        let accept = UserFrame(x8: 30)
        let write = UserFrame(x1: 1024, x2: 2048, x8: 4)
        let read = UserFrame(x1: 2048, x2: 2048, x8: 3)

        let external = socket()
        UserSpace.put(16, 0x0f02_000a_394a_0210) // 10.0.2.15:19001
        precondition(call(external, bind) == .value(0))
        precondition(call(external, listen) == .error(49))
        precondition(call(first, connect) == .error(61))
        net.release(external)

        UserSpace.put(16, 0x0100_007f_394a_0210) // 127.0.0.1:19001
        precondition(call(listener, bind) == .value(0))
        precondition(call(listener, accept) == .error(22))
        UserSpace.put(128, 1)
        let set = UserFrame(x1: 0xffff, x2: 0x800, x3: 128, x4: 4, x8: 105)
        precondition(call(listener, set) == .value(0))
        precondition(call(listener, listen) == .value(0))
        precondition(call(listener, accept) == .error(35))
        MACInterface.active = MACInterface(loopback: 0)
        precondition(call(first, connect) == .error(1))
        MACInterface.active?.loopback = 1
        precondition(call(first, connect) == .value(0))
        MACInterface.active?.loopback = 0
        precondition(call(first, write) == .error(1))
        MACInterface.active = nil
        precondition(call(second, connect) == .error(61)) // backlog is full
        precondition(net.sockets[listener].poll(5) == 1)
        precondition(call(listener, UserFrame(x3: 1, x8: 541)) == .error(22))
        precondition(call(listener, UserFrame(x1: 64, x2: .max, x8: 30)) == .error(14))

        // A short sockaddr receives the actual peer length. An EFAULT
        // above never consumed the child or installed a descriptor.
        UserSpace.put(32, 4)
        UserSpace.put(64, .max)
        let accept4 = UserFrame(x1: 64, x2: 32, x3: 0x3000_0000, x8: 541)
        guard case .value(let accepted) = call(listener, accept4) else { fatalError("accept4") }
        let child = Int(accepted)
        UserSpace.put(136, 4)
        let get = UserFrame(x1: 0xffff, x2: 0x800, x3: 128, x4: 136, x8: 118)
        precondition(call(child, get) == .value(0) && UserSpace.get(128, 4) == 0x800)
        precondition(call(first, get) == .value(0) && UserSpace.get(128, 4) == 0)
        precondition(call(child, set) == .value(0) && !net.sockets[child].noSignal)
        precondition(UserSpace.get(32, 4) == 16 && UserSpace.get(64, 2) == 0x0210)
        precondition(UserSpace.get(66, 2) == UInt16(net.sockets[first].local.port).byteSwapped)
        precondition(UserSpace.get(68, 4) == 0xffff_ffff && net.sockets[listener].poll(5) == 0)
        precondition(call(second, connect) == .value(0))
        net.release(listener)
        precondition(call(second, read) == .error(54)) // unaccepted child reset
        net.release(second)

        let payload = [UInt8](repeating: 0x7b, count: 256)
        MACInterface.active = MACInterface(loopback: 0)
        precondition(net.sendFile(first, payload.span) == .error(1))
        MACInterface.active = nil
        precondition(net.sendFile(first, payload.span) == .value(256))
        precondition(call(child, read) == .value(256))
        precondition(net.sendFile(first, payload.span) == .value(256))
        precondition(call(child, read) == .value(256))

        // Closing the listener leaves the accepted stream alive.
        UserSpace.put(100, 512)
        UserSpace.put(108, 8)
        UserSpace.put(116, .max)
        UserSpace.put(124, 8)
        precondition(call(first, UserFrame(x1: 100, x2: 2, x8: 121)) == .error(14))
        precondition(call(child, read) == .error(35))
        let blocks = net.sockets[child].bytes.count / 2048
        for _ in 0..<blocks { precondition(call(first, write) == .value(2048)) }
        precondition(net.sockets[first].poll(4) == 0 && call(first, write) == .error(35))
        precondition(net.sendFile(first, payload.span) == .error(35))
        precondition(call(child, read) == .value(2048) && net.sockets[first].poll(4) == 4)
        precondition(call(first, write) == .value(2048)) // wrap into freed space
        precondition(call(first, UserFrame(x1: 1, x8: 134)) == .value(0))
        precondition(call(first, write) == .error(32))
        for _ in 0..<blocks { precondition(call(child, read) == .value(2048)) }
        precondition(call(child, read) == .value(0))
        precondition(call(child, write) == .value(2048))
        net.release(child)
        precondition(call(first, read) == .value(2048) && call(first, read) == .value(0))
        net.release(first)

        // Client close before accept must not expose its replacement slot.
        let server = socket()
        let old = socket()
        precondition(call(server, bind) == .value(0) && call(server, listen) == .value(0))
        precondition(call(old, connect) == .value(0) && call(old, write) == .value(2048))
        net.release(old)
        let replacement = socket()
        precondition(replacement == old)
        guard case .value(let pending) = call(server, accept) else { fatalError("accept") }
        precondition(call(Int(pending), read) == .value(2048))
        precondition(call(Int(pending), read) == .value(0))
        precondition(call(Int(pending), write) == .error(32))
        net.release(Int(pending))
        precondition(net.sockets[replacement].tcp == .idle && net.sockets[replacement].used == 0)
        net.release(replacement)
        net.release(server)
        for i in 0..<net.sockets.count { precondition(net.sockets[i].proto == 0) }
        _ = net.service(now: 1)
        precondition(net.driver.output.isEmpty)
    }

    static func timeout() {
        var net = NetworkStack()
        connect(&net, nonblocking: true)
        for second in UInt64(1)...8 { _ = net.service(now: second * 1_000_000_000) }
        precondition(net.sockets[0].poll(4) & 8 != 0)
        let status = UserFrame(x1: 0xffff, x2: 0x1007, x3: 128, x4: 136, x8: 118)
        UserSpace.put(136, 4)
        precondition(net.call(status, index: 0, nonblocking: true) == .value(0))
        precondition(UserSpace.get(128, 4) == 60)
        precondition(net.call(status, index: 0, nonblocking: true) == .value(0))
        precondition(UserSpace.get(128, 4) == 0)
    }
}
