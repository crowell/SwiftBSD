#if NETWORK
// A polled, single-CPU IPv4 stack. No interrupt handler borrows the state.
// No user address or DMA pointer survives across calls.
enum Network {
    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var stack = NetworkStack()
    #else
    private static var stack = NetworkStack()
    #endif

    private static func access<T>(_ body: (inout NetworkStack) -> T) -> T {
        #if hasFeature(Embedded)
        unsafe body(&stack)
        #else
        body(&stack)
        #endif
    }

    static var interfaceRunning: Bool { access { $0.driver.online } }
    static var interfaceMAC: UInt64 { access { $0.driver.mac } }
    static var interfaceIPv4: UInt32? { interfaceRunning ? UInt32(NetworkAddress.guest) : nil }
    static let interfaceMask: UInt32 = 0xffff_ff00
    static let interfaceMTU: UInt32 = 1500

    static func initialize() -> Bool { access { $0.driver.start() } }
    static func service() -> Bool {
        let hz = SystemInfo.frequency
        guard hz >= 1000, hz <= 16_000_000_000 else { return false }
        let ticks = SystemInfo.monotonicTicks
        let now = (ticks / hz) &* 1_000_000_000 &+ (ticks % hz) * 1_000_000_000 / hz
        return access { $0.service(now: now) }
    }

    static func open(type: UInt64, protocolNumber: UInt64, uid: UInt64) -> ResultCode {
        access { $0.open(type: type, protocolNumber: protocolNumber, uid: uid) }
    }

    // FreeBSD nfsuserd uses a privileged kernel UDP client restricted
    // to 127.0.0.1. The kernel holds the slot, never a user descriptor.
    static func rpcLoopback(_ port: UInt16) -> ResultCode {
        access { stack in
            let opened = stack.open(type: 2, protocolNumber: 17, uid: 0)
            guard case .value(let number) = opened else { return opened }
            let index = Int(number)
            for i in 0..<stack.sockets.count {
                let local = NetworkAddress(ip: NetworkAddress.loopback, port: UInt64(1023 - i))
                if stack.bind(index, local) == nil {
                    stack.sockets[index].peer = NetworkAddress(ip: NetworkAddress.loopback, port: UInt64(port))
                    return opened
                }
            }
            stack.release(index)
            return .error(48)
        }
    }

    static var hasRPCBind: Bool {
        access { stack in
            for i in 0..<stack.sockets.count where stack.sockets[i].proto == 17 {
                let local = stack.sockets[i].local
                if local.port == 111 && (local.ip == 0 || local.ip == NetworkAddress.loopback) { return true }
            }
            return false
        }
    }

    static func release(_ index: Int) { access { $0.release(index) } }
    static func poll(_ index: Int, _ events: UInt16) -> UInt16 {
        access { stack in
            if stack.sockets[index].proto == 132 {
                return stack.sctp.poll(index, events, eof: stack.sockets[index].finReceived)
            }
            return stack.available(index) ? stack.sockets[index].poll(events) : 8
        }
    }
    static func count(_ index: Int) -> UInt64 {
        access { UInt64($0.sockets[index].proto == 132 ? $0.sctp.available(index) : $0.sockets[index].available) }
    }
    static func call(_ r: UserFrame, index: Int, nonblocking: Bool) -> ResultCode {
        access { $0.call(r, index: index, nonblocking: nonblocking) }
    }
}

struct NetworkStack {
    struct Neighbor {
        var ip: UInt64 = 0
        var mac: UInt64 = 0
        var expires: UInt64 = 0
    }
    var driver = NetworkDriver()
    var sctp = LocalSCTP()
    var sockets = InlineArray<8, NetworkSocket>(repeating: NetworkSocket())
    private var neighbors = InlineArray<8, Neighbor>(repeating: Neighbor())
    private var cursor = 0

    // Dillo's file service uses TCP on 127.0.0.1 even on the isolated
    // desktop. It never needs an emulated network card or a host listener.
    #if XFCE && !MULTIUSER
    private static let offlineTCP = true
    #else
    private static let offlineTCP = false
    #endif

    func available(_ index: Int) -> Bool {
        if driver.online { return true }
        guard Self.offlineTCP, sockets[index].proto == 6 else { return false }
        switch sockets[index].tcp {
        case .idle, .listening, .loopback, .failed: return true
        default: return false
        }
    }

    mutating func open(type: UInt64, protocolNumber proto: UInt64, uid: UInt64) -> ResultCode {
        guard driver.online || (Self.offlineTCP && type == 1) || (type == 5 && proto == 132)
        else { return .error(50) }
        let protocolID: UInt8
        switch type {
        case 5 where proto == 132: protocolID = 132
        case 1 where proto == 0 || proto == 6: protocolID = 6
        case 2 where proto == 0 || proto == 17: protocolID = 17
        case 3 where proto == 1:
            guard uid == 0 else { return .error(1) }
            protocolID = 1
        default: return .error(43)
        }
        for i in 0..<sockets.count where sockets[i].proto == 0 {
            sockets[i] = NetworkSocket()
            sockets[i].proto = protocolID
            sockets[i].owner = uid
            return .value(UInt64(i))
        }
        return .error(55)
    }

    mutating func release(_ index: Int) {
        if sockets[index].proto == 132 {
            closeSCTP(index)
            return
        }
        if sockets[index].tcp == .listening || sockets[index].tcp == .loopback {
            closeLocal(index)
            return
        }
        if sockets[index].tcp == .connecting { sockets[index].proto = 0; return }
        sockets[index].detached = true
        sockets[index].finishWrite()
        if sockets[index].outgoing.count == 0 && !sockets[index].ackNeeded { sockets[index].proto = 0 }
    }

    private mutating func arp(_ packet: NetworkFrame, now: UInt64) {
        guard packet.count >= 42, packet.get(14, 6) == 0x0001_0800_0604,
              packet.get(38, 4) == NetworkAddress.guest else { return }
        let source = packet.get(28, 4)
        let mac = packet.get(22, 6)
        guard source >> 8 == NetworkAddress.guest >> 8, source != NetworkAddress.guest,
              mac != 0, mac & (1 << 40) == 0, mac == packet.get(6, 6) else { return }
        if packet.get(20) == 1 {
            var response = NetworkFrame()
            response.arp(driver.mac, to: source, replyTo: mac)
            _ = driver.transmit(response)
        } else if packet.get(20) != 2 || packet.get(32, 6) != driver.mac {
            return
        }
        for i in 0..<neighbors.count where neighbors[i].ip == source {
            if neighbors[i].mac == 0 {
                for s in 0..<sockets.count where sockets[s].outgoing.count > 0 {
                    let target = NetworkAddress(ip: sockets[s].outgoing.get(30, 4))
                    if target.hop == source { sockets[s].retryAt = 0 }
                }
            }
            neighbors[i].mac = mac
            neighbors[i].expires = now &+ 60_000_000_000
            return
        }
    }

    // The QEMU user-mode network is 10.0.2.0/24. Resolve the gateway or a
    // directly attached neighbor. Only replies to a tracked request are used.
    private mutating func resolve(_ hop: UInt64, now: UInt64) -> UInt64? {
        var index: Int?
        for i in 0..<neighbors.count where neighbors[i].ip == hop {
            if neighbors[i].expires > now {
                return neighbors[i].mac == 0 ? nil : neighbors[i].mac
            }
            index = i
        }
        let i = index ?? cursor
        if index == nil { cursor = (cursor + 1) % neighbors.count }
        var request = NetworkFrame()
        request.arp(driver.mac, to: hop)
        if driver.transmit(request) {
            neighbors[i] = Neighbor(ip: hop, mac: 0, expires: now &+ 250_000_000)
        }
        return nil
    }

    private mutating func deliver(_ packet: inout NetworkFrame, now: UInt64, loop: Bool = false) {
        guard let start = packet.validateIPv4() else { return }
        let proto = packet.bytes[23]
        let destination = packet.get(30, 4)
        let source = NetworkAddress(ip: packet.get(26, 4), port: proto == 1 ? 0 : packet.get(start))
        guard source.unicast, loop || !source.local,
              destination == NetworkAddress.guest || (loop && destination == NetworkAddress.loopback) else { return }
        if proto == 1 && packet.bytes[start] == 8 && packet.bytes[start + 1] == 0 {
            var reply = NetworkFrame()
            reply.count = NetworkFrame.transport + packet.count - start
            for j in 0..<(packet.count - start) { reply.bytes[NetworkFrame.transport + j] = packet.bytes[start + j] }
            reply.bytes[NetworkFrame.transport] = 0
            reply.finish(from: destination, to: source.ip, proto: 1)
            if loop { deliver(&reply, now: now, loop: true) }
            else {
                reply.ethernet(from: driver.mac, to: packet.get(6, 6))
                _ = driver.transmit(reply)
            }
            return
        }
        // Deliver unicast UDP to one matching socket. Connected and
        // specifically bound sockets take priority over wildcards.
        var udp: Int?
        var rank = -1
        for i in 0..<sockets.count where sockets[i].proto == proto {
            let local = sockets[i].local
            let peer = sockets[i].peer
            if local.ip != 0 && local.ip != destination { continue }
            if peer.ip != 0 && peer != source { continue }
            if proto == 1 {
                sockets[i].enqueue(packet, from: 14, source: source, now: now)
            } else if local.port != 0 && local.port == packet.get(start + 2) {
                if proto == 6 { sockets[i].receiveTCP(packet, at: start) }
                else {
                    let score = (peer.ip == 0 ? 0 : 2) + (local.ip == 0 ? 0 : 1)
                    if score > rank { udp = i; rank = score }
                }
            }
        }
        if let udp { sockets[udp].enqueue(packet, from: start + 8, source: source, now: now) }
    }

    // Return true when a waiter should recheck its socket. The work per
    // invocation stays bounded even with continuous network input.
    mutating func service(now: UInt64) -> Bool {
        guard driver.online else { return false }
        let wire = MACInterface.allows(loop: false)
        let loop = MACInterface.allows(loop: true)
        var changed = false
        var packet = NetworkFrame()
        for _ in 0..<16 {
            guard driver.receive(&packet) else { break }
            // Drain the device even when dropping input. This gate also
            // suppresses automatic ARP and ICMP replies.
            if !wire { continue }
            guard packet.count >= 14, packet.get(0, 6) == driver.mac || packet.get(0, 6) == 0xffff_ffff_ffff else { continue }
            if packet.get(12) == 0x0806 { arp(packet, now: now) }
            else if packet.get(12) == 0x0800 { deliver(&packet, now: now) }
            changed = true
        }
        for i in 0..<sockets.count where sockets[i].proto != 0 {
            if sockets[i].proto == 132 { continue }
            if sockets[i].tcp == .listening || sockets[i].tcp == .loopback { continue }
            if sockets[i].writeClosed { sockets[i].finishWrite() }
            // An outstanding packet or retransmission may predate a
            // policy change. Reject it before any ARP or driver call.
            if !wire || !loop {
                let pending = sockets[i].outgoing.count > 0
                let local = pending && NetworkAddress(ip: sockets[i].outgoing.get(30, 4)).local
                if (!wire && sockets[i].ackNeeded) || (pending && !(local ? loop : wire)) {
                    sockets[i].fail(1)
                    if sockets[i].detached { sockets[i].proto = 0 }
                    changed = true
                    continue
                }
            }
            if sockets[i].ackNeeded, let mac = resolve(sockets[i].peer.hop, now: now) {
                sockets[i].segment(&packet, flags: 0x10)
                packet.ethernet(from: driver.mac, to: mac)
                if driver.transmit(packet) { sockets[i].ackNeeded = false }
            }
            if sockets[i].outgoing.count > 0 && sockets[i].retryAt <= now {
                let target = NetworkAddress(ip: sockets[i].outgoing.get(30, 4))
                if sockets[i].attempts >= 6 {
                    sockets[i].fail(sockets[i].proto == 6 ? 60 : 65)
                    changed = true
                } else if target.local {
                    packet = sockets[i].outgoing
                    sockets[i].outgoing.count = 0
                    deliver(&packet, now: now, loop: true)
                    changed = true
                } else if let mac = resolve(target.hop, now: now) {
                    sockets[i].outgoing.ethernet(from: driver.mac, to: mac)
                    let sent = driver.transmit(sockets[i].outgoing)
                    if sent && sockets[i].proto != 6 {
                        sockets[i].outgoing.count = 0
                        changed = true
                    } else {
                        // Back off on missing ACKs. A stalled device must
                        // also be bounded, including after the last close.
                        let delay: UInt64 = sent ? 500_000_000 << min(sockets[i].attempts, 2) : 250_000_000
                        sockets[i].retryAt = now &+ delay
                        sockets[i].attempts += 1
                    }
                } else {
                    // Retry promptly on ARP reply, without busy resending ARP.
                    if sockets[i].retryAt != 0 { sockets[i].attempts += 1 }
                    sockets[i].retryAt = now &+ 250_000_000
                }
            }
            if sockets[i].detached && sockets[i].outgoing.count == 0 && !sockets[i].ackNeeded {
                sockets[i].proto = 0
            }
        }
        return changed || !driver.online
    }
}
#endif
