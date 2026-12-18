#if NETWORK
extension NetworkStack {
    private func occupied(_ port: UInt64, proto: UInt8, ipv6: Bool) -> Bool {
        for i in 0..<sockets.count where sockets[i].proto == proto && sockets[i].ipv6 == ipv6 && sockets[i].local.port == port {
            return true
        }
        return false
    }

    mutating func bind(_ index: Int, _ local: NetworkAddress) -> UInt64? {
        let proto = sockets[index].proto
        let ipv6 = sockets[index].ipv6
        guard sockets[index].local == NetworkAddress() else { return 22 }
        guard local.ip == 0 || local.local else { return 49 }
        var port = local.port
        if proto == 1 {
            port = 0
        } else if port != 0 {
            guard port >= 1024 || sockets[index].owner == 0 else { return 13 }
            for i in 0..<sockets.count where sockets[i].proto == proto && sockets[i].ipv6 == ipv6 && sockets[i].local.port == port {
                let ip = sockets[i].local.ip
                if ip != 0 && local.ip != 0 && ip != local.ip { continue }
                guard sockets[index].reusePort, sockets[i].reusePort,
                      sockets[index].owner == sockets[i].owner else { return 48 }
            }
        } else {
            let range = sockets[index].portRange
            guard range != 2 || sockets[index].owner == 0 else { return 13 }
            let first: UInt64 = range == 2 ? 600 : range == 1 ? 49152 : 10000
            let last: UInt64 = range == 2 ? 1023 : 65535
            let random = cpu_random()
            guard random != 0 else { return 5 }
            // At most sockets.count - 1 candidates can already be in use.
            for attempt in 0..<sockets.count {
                port = first + ((random &+ UInt64(attempt)) % (last - first + 1))
                if !occupied(port, proto: proto, ipv6: ipv6) { break }
            }
        }
        sockets[index].local = NetworkAddress(ip: local.ip, port: port)
        return nil
    }

    private mutating func connect(_ r: UserFrame, index: Int, nonblocking: Bool) -> ResultCode {
        let proto = sockets[index].proto
        if r.x8 == 98 && proto == 6 {
            switch sockets[index].tcp {
            case .listening: return .error(22)
            case .loopback: return .error(56)
            case .connecting: return .error(nonblocking ? 37 : 35)
            case .connected:
                guard sockets[index].connectingCall else { return .error(56) }
                sockets[index].connectingCall = false
                return .value(0)
            case .failed(let reason): return .error(reason)
            case .idle: break
            }
        }
        var address = NetworkAddress()
        if let error = NetworkAddress.load(r.x1, length: r.x2, into: &address, ipv6: sockets[index].ipv6) { return .error(error) }
        if !driver.online && address.ip != NetworkAddress.loopback {
            guard r.x8 == 104 && address.ip == 0 else { return .error(50) }
        }
        if r.x8 == 104 {
            if let error = bind(index, address) { return .error(error) }
            return .value(0)
        }
        guard address.unicast, proto == 1 || address.port != 0 else { return .error(49) }
        if sockets[index].local == NetworkAddress(), let error = bind(index, NetworkAddress()) {
            return .error(error)
        }
        let source = address.ip == NetworkAddress.loopback ? NetworkAddress.loopback : NetworkAddress.guest
        guard sockets[index].local.ip == 0 || sockets[index].local.ip == source else { return .error(49) }
        if proto == 6 && !MACInterface.allows(loop: address.local) { return .error(1) }
        if proto == 6 && address.local { return connectLocal(index, to: address) }
        let random = proto == 6 ? cpu_random() : 1
        guard random != 0 else { return .error(5) }
        sockets[index].local.ip = source
        if proto == 1 { address.port = 0 }
        sockets[index].peer = address
        guard proto == 6 else { return .value(0) }
        var syn = NetworkFrame()
        sockets[index].tcp = .connecting
        sockets[index].connectingCall = !nonblocking
        sockets[index].sendNext = UInt32(truncatingIfNeeded: random)
        sockets[index].segment(&syn, flags: 2)
        sockets[index].queue(syn, advance: 1)
        return .error(nonblocking ? 36 : 35) // EINPROGRESS, or retry after wakeup
    }

    mutating func call(_ r: UserFrame, index: Int, nonblocking: Bool) -> ResultCode {
        if sockets[index].proto == 132 { return callSCTP(r, index: index) }
        guard available(index) else { return .error(50) }
        switch r.x8 {
        case 3, 27, 29, 120:
            let result = sockets[index].receive(r)
            updateLocalWindow(index)
            return result
        case 4, 28, 121, 133:
            if sockets[index].proto == 17 && sockets[index].local.port == 0,
               let error = bind(index, NetworkAddress()) { return .error(error) }
            var io = NetworkIO()
            if let reason = io.load(r, receiving: false) { return .error(reason) }
            if io.flags & ~0x20080 != 0 { return .error(45) } // NOSIGNAL, DONTWAIT
            if sockets[index].error != 0 {
                defer { sockets[index].error = 0 }
                return .error(sockets[index].error)
            }
            guard !sockets[index].writeClosed else { return .error(32) }
            if sockets[index].sendingFile { return .error(35) }
            if sockets[index].tcp == .loopback { return writeLocal(index, io: io) }
            var target = sockets[index].peer
            if io.name != 0 {
                guard target.ip == 0 else { return .error(56) }
                if let reason = NetworkAddress.load(io.name, length: io.nameLength, into: &target,
                                                    ipv6: sockets[index].ipv6) { return .error(reason) }
            }
            // A UDP datagram on lo0 can exceed the Ethernet MTU. Small
            // online IPv4 packets retain the queued driver path. Observe
            // its backpressure before allowing a large packet past it.
            if sockets[index].proto == 17 {
                if !driver.online && target.ip != NetworkAddress.loopback { return .error(50) }
                if target.ip == NetworkAddress.loopback &&
                   (!driver.online || sockets[index].ipv6 || io.size > 1472) {
                    return sendLoopbackUDP(index, io: io, target: target)
                }
            }
            return sockets[index].send(io, to: target)
        case 30, 541:
            return accept(r, index: index)
        case 106:
            return listen(index, backlog: Int32(truncatingIfNeeded: r.x1))
        case 31, 32:
            let address = r.x8 == 31 ? sockets[index].peer : sockets[index].local
            if r.x8 == 31 && address.ip == 0 { return .error(57) }
            return address.store(r.x1, length: r.x2, ipv6: sockets[index].ipv6) ? .value(0) : .error(14)
        case 98, 104:
            return connect(r, index: index, nonblocking: nonblocking)
        case 105, 118:
            let result = sockets[index].option(r)
            if r.x8 == 105, !sockets[index].options.noPush, let peer = sockets[index].loopPeer {
                sockets[peer].withheld = 0
            }
            return result
        case 134:
            let how = r.x1 & 0xffff_ffff
            guard how <= 2 else { return .error(22) }
            guard sockets[index].peer.ip != 0 else { return .error(57) }
            if how != 1 {
                sockets[index].readClosed = true
                // Preserve the ring tail for bytes awaiting a gap.
                let tail = sockets[index].head + sockets[index].used
                sockets[index].head = tail % sockets[index].bytes.count
                sockets[index].used = 0
                sockets[index].withheld = 0
                sockets[index].queued = 0
                updateLocalWindow(index)
            }
            if how != 0 {
                sockets[index].finishWrite()
                if let peer = sockets[index].loopPeer {
                    sockets[index].finSent = true
                    sockets[peer].withheld = 0
                    sockets[peer].finReceived = true
                }
            }
            return .value(0)
        default: return .error(45)
        }
    }
}

private extension NetworkSocket {
    mutating func send(_ io: NetworkIO, to target: NetworkAddress) -> ResultCode {
        if proto == 6 && !stream { return .error(57) }
        guard target.unicast, proto == 1 || target.port != 0 else { return .error(39) }
        guard MACInterface.allows(loop: target.local) else { return .error(1) }
        let source = target.ip == NetworkAddress.loopback ? NetworkAddress.loopback : NetworkAddress.guest
        guard local.ip == 0 || local.ip == source else { return .error(49) }
        if proto == 6 { return writeTCP(io) }
        let start = NetworkFrame.transport + (proto == 17 ? 8 : 0)
        let n = Int(io.size)
        var packet = NetworkFrame()
        guard n <= packet.bytes.count - start, proto != 1 || n >= 8 else { return .error(40) }
        guard writable else { return .error(35) }
        packet.count = start + n
        guard io.copyIn(&packet, at: start) else { return .error(14) }
        if proto == 17 {
            packet.put(34, local.port)
            packet.put(36, target.port)
            packet.put(38, UInt64(n + 8))
        } else if packet.get(34) != 0x0800 {
            return .error(45) // raw ICMP sends limited to Echo Request
        }
        packet.finish(from: source, to: target.ip, proto: proto, ttl: ttl)
        queue(packet)
        return .value(UInt64(n))
    }

    mutating func receive(_ r: UserFrame) -> ResultCode {
        var io = NetworkIO()
        if let reason = io.load(r, receiving: true) { return .error(reason) }
        let allowed: UInt64 = proto == 17 ? 0x92 : 0x82 // PEEK, TRUNC (UDP), DONTWAIT
        guard io.flags & ~allowed == 0 else { return .error(45) }
        if proto == 6 && io.size == 0 { return .value(0) }
        if !readable {
            if error != 0 { defer { error = 0 }; return .error(error) }
            if eof { return .value(0) }
            if proto == 6 && !stream { return .error(57) }
            return .error(35)
        }
        let n = min(available, Int(io.size))
        guard io.copyOut(&self, length: n) else { return .error(14) }
        let reported = io.flags & 0x10 != 0 ? available : n
        if io.flags & 2 == 0 { consume(n) }
        return .value(UInt64(reported))
    }
}
#endif
