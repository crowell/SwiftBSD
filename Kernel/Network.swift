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

    #if arch(x86_64) && NATIVE_DISK && !XFCE && VIRTIO
    static var usingE1000: Bool { access { $0.driver.usingE1000 } }
    #endif
    static var interfaceRunning: Bool { access { $0.driver.online } }
    static var interfaceMAC: UInt64 { access { $0.driver.mac } }
    static var interfaceIPv4: UInt32? { interfaceRunning ? UInt32(NetworkAddress.guest) : nil }
    static var interfaceMask: UInt32 { UInt32(NetworkAddress.mask) }
    static let interfaceMTU: UInt32 = 1500

    static func initialize() -> Bool {
        access { stack in
            guard stack.driver.start() else { return false }
            #if NATIVE_DISK && !XFCE
            let seed = cpu_random() ^ SystemInfo.monotonicTicks ^ stack.driver.mac
            let client = NetworkDHCP(mac: stack.driver.mac, transaction: UInt32(truncatingIfNeeded: seed))
            guard let lease = client.acquire(&stack.driver, clock: { timestamp }) else {
                stack.driver.markOffline()
                Console.write("No DHCP reply or QEMU gateway\n")
                return false
            }
            NetworkAddress.configure(guest: lease.address, router: lease.router,
                                     mask: lease.mask, dns: lease.dns)
            #endif
            return true
        }
    }

    static var timestamp: UInt64? {
        let hz = SystemInfo.frequency
        guard hz >= 1000, hz <= 16_000_000_000 else { return nil }
        let ticks = SystemInfo.monotonicTicks
        return (ticks / hz) &* 1_000_000_000 &+ (ticks % hz) * 1_000_000_000 / hz
    }

    static func service() -> Bool {
        guard let now = timestamp else { return false }
        return access { $0.service(now: now) }
    }

    static func open(type: UInt64, protocolNumber: UInt64, uid: UInt64, ipv6: Bool) -> ResultCode {
        access { $0.open(type: type, protocolNumber: protocolNumber, uid: uid, ipv6: ipv6) }
    }

    // FreeBSD nfsuserd uses a privileged kernel UDP client restricted
    // to 127.0.0.1. The kernel holds the slot, never a user descriptor.
    static func rpcLoopback(_ port: UInt16) -> ResultCode { access { $0.rpcLoopback(port) } }

    static func lockService(_ r: UserFrame, tid: UInt64, now: UInt64, timeout: inout UInt64?) -> ResultCode? {
        access { $0.runNLM(r, tid: tid, now: now, timeout: &timeout) }
    }

    @discardableResult
    static func stopLockService(_ tid: UInt64) -> Bool { access { $0.stopNLM(tid) } }

    static func sendFileError(_ index: Int) -> UInt64? {
        access { stack in
            if stack.sockets[index].proto != 6 { return 22 }
            if !stack.sockets[index].stream { return 57 }
            return nil
        }
    }

    static func claimWriter(_ index: Int) -> Bool {
        access { stack in
            guard !stack.sockets[index].sendingFile else { return false }
            stack.sockets[index].sendingFile = true
            return true
        }
    }

    static func releaseWriter(_ index: Int) { access { $0.sockets[index].sendingFile = false } }

    static func sendFile(_ index: Int, _ bytes: Span<UInt8>) -> ResultCode {
        access { $0.sendFile(index, bytes) }
    }

    static func release(_ index: Int) { access { $0.release(index) } }
    static func suppressesSignal(_ index: Int) -> Bool { access { $0.sockets[index].noSignal } }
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
    var manager: LocalNLM?
    #if XFCE && PACKAGES
    // Browsers use concurrent streams, DNS sockets and speculative connections.
    // Construct the slots in place. The repeating-value initializer
    // materializes a second 1.2 MiB socket table on the boot stack.
    var sockets = InlineArray<32, NetworkSocket> { _ in NetworkSocket() }
    #else
    var sockets = InlineArray<8, NetworkSocket>(repeating: NetworkSocket())
    #endif
    // A detached TCP stream remains active through its final ACK. The hot
    // service path visits only occupied slots, independent of pool capacity.
    private var active: UInt32 = 0
    private var neighbors = InlineArray<8, Neighbor>(repeating: Neighbor())
    private var cursor = 0

    func available(_ index: Int) -> Bool {
        if driver.online || sockets[index].proto == 17 { return true }
        guard sockets[index].proto == 6 else { return false }
        switch sockets[index].tcp {
        case .idle, .listening, .loopback, .failed: return true
        default: return false
        }
    }

    mutating func open(type: UInt64, protocolNumber proto: UInt64, uid: UInt64,
                       ipv6: Bool = false) -> ResultCode {
        guard !ipv6 || type == 1 || type == 2 else { return .error(47) }
        guard driver.online || type == 1 || type == 2 || (type == 5 && proto == 132)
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
        guard let i = allocate(protocolID, uid: uid) else { return .error(55) }
        sockets[i].ipv6 = ipv6
        return .value(UInt64(i))
    }

    mutating func allocate(_ proto: UInt8, uid: UInt64) -> Int? {
        let i = (~active).trailingZeroBitCount
        guard i < sockets.count else { return nil }
        sockets[i] = NetworkSocket()
        sockets[i].proto = proto
        sockets[i].owner = uid
        active |= 1 << i
        return i
    }

    mutating func reclaim(_ index: Int) {
        sockets[index].proto = 0
        active &= ~(1 << index)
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
        if sockets[index].tcp == .connecting { reclaim(index); return }
        sockets[index].detached = true
        sockets[index].finishWrite()
        if sockets[index].drained { reclaim(index) }
    }

    private mutating func arp(_ packet: NetworkFrame, now: UInt64) {
        guard packet.count >= 42, packet.get(14, 6) == 0x0001_0800_0604,
              packet.get(38, 4) == NetworkAddress.guest else { return }
        let source = packet.get(28, 4)
        let mac = packet.get(22, 6)
        guard source & NetworkAddress.mask == NetworkAddress.guest & NetworkAddress.mask,
              source != NetworkAddress.guest,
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

    // Resolve the gateway or a directly attached neighbor. Only replies
    // to a tracked request are used.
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

    // One receiver per unicast UDP packet. Connected peers take
    // precedence over unconnected sockets, then specific local binds.
    func udpReceiver(_ target: NetworkAddress, from source: NetworkAddress, ipv6: Bool) -> Int? {
        var best: Int?
        var rank = -1
        var candidates = active
        while candidates != 0 {
            let i = candidates.trailingZeroBitCount
            candidates &= candidates &- 1
            guard sockets[i].proto == 17, sockets[i].ipv6 == ipv6 else { continue }
            let local = sockets[i].local
            let peer = sockets[i].peer
            guard local.port != 0, local.port == target.port,
                  local.ip == 0 || local.ip == target.ip, peer.ip == 0 || peer == source else { continue }
            let score = (peer.ip == 0 ? 0 : 2) + (local.ip == 0 ? 0 : 1)
            if score > rank { best = i; rank = score }
        }
        return best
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
        if proto == 17 {
            let target = NetworkAddress(ip: destination, port: packet.get(start + 2))
            if let udp = udpReceiver(target, from: source, ipv6: false) {
                sockets[udp].enqueue(packet, from: start + 8, source: source, now: now)
            }
            return
        }
        var candidates = active
        while candidates != 0 {
            let i = candidates.trailingZeroBitCount
            candidates &= candidates &- 1
            guard sockets[i].proto == proto, !sockets[i].ipv6 else { continue }
            let local = sockets[i].local
            let peer = sockets[i].peer
            if local.ip != 0 && local.ip != destination { continue }
            if peer.ip != 0 && peer != source { continue }
            if proto == 1 {
                sockets[i].enqueue(packet, from: 14, source: source, now: now)
            } else if proto == 6 && local.port != 0 && local.port == packet.get(start + 2) {
                sockets[i].receiveTCP(packet, at: start)
            }
        }
    }

    // Return true when a waiter should recheck its socket. The work per
    // invocation stays bounded even with continuous network input.
    mutating func service(now: UInt64) -> Bool {
        guard driver.online else { return false }
        let wire = MACInterface.allows(loop: false)
        let loop = MACInterface.allows(loop: true)
        var changed = false
        var packet = NetworkFrame()
        var received = false
        for _ in 0..<16 {
            guard driver.receive(&packet) else { break }
            received = true
            // Drain the device even when dropping input. This gate also
            // suppresses automatic ARP and ICMP replies.
            if !wire { continue }
            guard packet.count >= 14, packet.get(0, 6) == driver.mac || packet.get(0, 6) == 0xffff_ffff_ffff else { continue }
            if packet.get(12) == 0x0806 { arp(packet, now: now) }
            else if packet.get(12) == 0x0800 { deliver(&packet, now: now) }
            changed = true
        }
        if received { driver.replenish() }
        var pending = active
        while pending != 0 {
            let i = pending.trailingZeroBitCount
            pending &= pending &- 1
            if sockets[i].proto == 132 { continue }
            if sockets[i].tcp == .listening || sockets[i].tcp == .loopback { continue }
            if sockets[i].writeClosed { sockets[i].finishWrite() }
            else if sockets[i].following.count != 0 { sockets[i].flushTCP() }
            // An outstanding packet or retransmission may predate a
            // policy change. Reject it before any ARP or driver call.
            if !wire || !loop {
                let pending = sockets[i].outgoing.count > 0
                let local = pending && NetworkAddress(ip: sockets[i].outgoing.get(30, 4)).local
                if (!wire && (sockets[i].ackNeeded || sockets[i].following.count != 0)) ||
                    (pending && !(local ? loop : wire)) {
                    sockets[i].fail(1)
                    if sockets[i].detached { reclaim(i) }
                    changed = true
                    continue
                }
            }
            if sockets[i].drainExpired(now: now) { reclaim(i); continue }
            if wire && sockets[i].keepaliveDue(now: now) {
                let mac = resolve(sockets[i].peer.hop, now: now)
                sockets[i].serviceKeepalive(now: now, mac: mac, driver: &driver)
                if sockets[i].error != 0 { changed = true }
            }
            if sockets[i].ackNeeded, let mac = resolve(sockets[i].peer.hop, now: now) {
                sockets[i].segment(&packet, flags: 0x10)
                packet.ethernet(from: driver.mac, to: mac)
                let copies = max(1, sockets[i].duplicateACKs)
                for _ in 0..<copies {
                    guard driver.transmit(packet) else { break }
                    sockets[i].ackNeeded = false
                    sockets[i].duplicateACKs = 0
                }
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
                        if sent { sockets[i].primarySent = true }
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
            if wire && sockets[i].canFollow, let mac = resolve(sockets[i].peer.hop, now: now) {
                sockets[i].sendFollowing(mac, driver: &driver)
            }
            if sockets[i].detached && sockets[i].drained {
                reclaim(i)
            }
        }
        return changed || !driver.online
    }
}
#endif
