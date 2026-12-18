#if NETWORK
// NLM version 4, loopback UDP only. Each invocation of the suspended
// nlm_syscall handles at most one datagram in its original thread. Socket
// slots and value types are the only state retained across sleeps.
struct LocalNLM {
    enum Stage { case lookup, register, monitor, listening }
    let tid: UInt64
    let client: Int
    let server: Int
    let endpoint: Endpoint
    let graceUntil: UInt64
    var xid: UInt32
    var monitor: UInt16 = 0
    var stage = Stage.lookup
    var ready: Bool { stage == .listening }

    // rpc.lockd passes an array of (netid, universal address) strings.
    // Parse both user and RPCBIND input through the same restricted decoder.
    struct Endpoint {
        var bytes = InlineArray<17, UInt8>(repeating: 0)
        var count = 0

        var port: UInt16? {
            let host = "127.0.0.1.".utf8Span.span
            guard count >= host.count + 3, count <= bytes.count else { return nil }
            for i in 0..<host.count where bytes[i] != host[i] { return nil }
            var high: UInt16?
            var value: UInt16 = 0
            var digits = 0
            for i in host.count..<count {
                let byte = bytes[i]
                if byte == 46 {
                    guard high == nil && digits > 0 else { return nil }
                    high = value
                    value = 0
                    digits = 0
                } else {
                    guard byte >= 48 && byte <= 57 && digits < 3 else { return nil }
                    value = value * 10 + UInt16(byte - 48)
                    if value > 255 { return nil }
                    digits += 1
                }
            }
            guard let high, digits > 0 else { return nil }
            let port = high << 8 | value
            return port > 0 ? port : nil
        }

        mutating func read(_ list: UInt64) -> UInt64? {
            guard let (netid, address) = UserSpace.read(list, 16, { ($0.field(0, 8), $0.field(8, 8)) })
            else { return 14 }
            guard let udp = UserSpace.read(netid, 4, { $0.field(0) == 0x0070_6475 }) else { return 14 }
            guard udp else { return 45 }
            for i in 0...bytes.count {
                guard let byte = UserSpace.read(address &+ UInt64(i), 1, { $0[0] }) else { return 14 }
                if byte == 0 { count = i; return port == nil ? 22 : nil }
                if i == bytes.count { return 22 }
                bytes[i] = byte
            }
            return 22
        }
    }

    // An XDR message fits exactly one unfragmented IPv4/UDP packet.
    // Decode only complete 32-bit fields and bounds-check opaque data
    // including its padding. Replies include only explicitly written bytes.
    private struct Message {
        static let start = NetworkFrame.transport + 8
        var packet = NetworkFrame()
        var position = start
        var count = start

        mutating func load(_ socket: inout NetworkSocket) {
            let n = socket.available
            if n <= packet.bytes.count - count {
                for i in 0..<n { packet.bytes[count + i] = socket.bytes[(socket.head + i) % socket.bytes.count] }
                count += n
            }
            socket.consume(n)
        }

        mutating func word() -> UInt32? {
            guard position + 4 <= count else { return nil }
            defer { position += 4 }
            return UInt32(packet.get(position, 4))
        }

        mutating func opaque(limit: Int) -> Range<Int>? {
            guard let n = word(), n <= limit else { return nil }
            let start = position
            let padded = (Int(n) + 3) & ~3
            guard padded <= count - position else { return nil }
            position += padded
            return start..<start + Int(n)
        }

        mutating func put(_ word: UInt32) {
            // Outgoing messages have a fixed header and at most one
            // opaque field of up to 1024 bytes from the request.
            packet.put(count, UInt64(word), 4)
            count += 4
        }

        mutating func text(_ bytes: Span<UInt8>) {
            put(UInt32(bytes.count))
            for i in 0..<bytes.count { packet.bytes[count + i] = bytes[i] }
            count += (bytes.count + 3) & ~3
        }

        consuming func send(_ socket: inout NetworkSocket, to port: UInt64) {
            packet.count = count
            packet.put(34, socket.local.port)
            packet.put(36, port)
            packet.put(38, UInt64(count - NetworkFrame.transport))
            packet.finish(from: NetworkAddress.loopback, to: NetworkAddress.loopback, proto: 17)
            socket.queue(packet)
        }
    }

    mutating func request(_ socket: inout NetworkSocket) {
        xid &+= 1
        var msg = Message()
        msg.put(xid)
        msg.put(0) // CALL
        msg.put(2) // RPC version
        let nsm = stage == .monitor
        msg.put(nsm ? 100024 : 100000)
        msg.put(nsm ? 1 : 4)
        msg.put(nsm ? 4 : stage == .lookup ? 3 : 1)
        // AUTH_SYS, uid 0, gid 0, no supplemental groups.
        msg.put(1)
        msg.put(28)
        msg.put(0)
        msg.text("SwiftBSD".utf8Span.span)
        msg.put(0)
        msg.put(0)
        msg.put(0)
        msg.put(0)
        msg.put(0)
        if nsm {
            // SM_UNMON_ALL, the same my_id as FreeBSD's nlm_server_main.
            msg.text("NFS NLM".utf8Span.span)
            msg.put(0)
            msg.put(0)
            msg.put(0)
        } else {
            // Discover the local status monitor, then publish our v4 endpoint.
            msg.put(stage == .lookup ? 100024 : 100021)
            msg.put(stage == .lookup ? 1 : 4)
            msg.text("udp".utf8Span.span)
            if stage == .lookup { msg.put(0) }
            else { msg.text(endpoint.bytes.span.extracting(0..<endpoint.count)) }
            msg.put(0)
        }
        let port = nsm ? UInt64(monitor) : 111
        socket.peer.port = port
        msg.send(&socket, to: port)
    }

    mutating func advance(_ socket: inout NetworkSocket) -> Bool {
        let source = socket.messages[socket.first].source
        var msg = Message()
        msg.load(&socket)
        if source != socket.peer || msg.word() != xid { return true }
        guard msg.word() == 1, msg.word() == 0, msg.word() == 0, msg.word() == 0,
              msg.word() == 0 else { return false } // accepted, AUTH_NONE, SUCCESS
        switch stage {
        case .lookup:
            guard let range = msg.opaque(limit: 17) else { return false }
            var destination = Endpoint()
            destination.count = range.count
            for i in 0..<range.count { destination.bytes[i] = msg.packet.bytes[range.lowerBound + i] }
            guard let port = destination.port else { return false }
            monitor = port
            stage = .register
        case .register:
            guard msg.word() == 1 else { return false }
            stage = .monitor
        case .monitor:
            guard msg.word() != nil else { return false } // SM state
            stage = .listening
        case .listening: return false
        }
        if !ready { request(&socket) }
        return true
    }

    func serve(_ socket: inout NetworkSocket, now: UInt64) {
        let source = socket.messages[socket.first].source
        var msg = Message()
        msg.load(&socket)
        guard source.ip == NetworkAddress.loopback, source.port > 0,
              let xid = msg.word(), msg.word() == 0, msg.word() == 2,
              let program = msg.word(), let version = msg.word(), let proc = msg.word(),
              let credential = msg.word(), msg.opaque(limit: 400) != nil,
              msg.word() != nil, msg.opaque(limit: 400) != nil else { return }
        var reply = Message()
        reply.put(xid)
        reply.put(1) // REPLY
        if credential > 1 {
            reply.put(1) // MSG_DENIED
            reply.put(1) // AUTH_ERROR
            reply.put(1) // AUTH_BADCRED
        } else {
            reply.put(0) // MSG_ACCEPTED
            reply.put(0) // AUTH_NONE
            reply.put(0)
            if program != 100021 {
                reply.put(1) // PROG_UNAVAIL
            } else if version != 4 {
                reply.put(2) // PROG_MISMATCH
                reply.put(4)
                reply.put(4)
            } else if proc == 0 {
                reply.put(0) // NLM4_NULL
            } else if (1...4).contains(proc) {
                answer(&msg, proc, now, &reply)
            } else {
                reply.put(3) // PROC_UNAVAIL
            }
        }
        reply.send(&socket, to: source.port)
    }

    private func answer(_ msg: inout Message, _ proc: UInt32, _ now: UInt64, _ reply: inout Message) {
        // NLM4_TEST, LOCK, CANCEL and UNLOCK share a cookie and an nlm4_lock.
        guard let cookie = msg.opaque(limit: 1024),
              (proc != 2 && proc != 3) || msg.word() != nil,
              proc == 4 || msg.word() != nil,
              msg.opaque(limit: 1024) != nil, let handle = msg.opaque(limit: 1024),
              handle.count == 28, msg.opaque(limit: 1024) != nil,
              msg.word() != nil, msg.count - msg.position >= 16 else {
            reply.put(4) // GARBAGE_ARGS
            return
        }
        msg.position += 16 // offset and length
        var reclaim = false
        if proc == 2 {
            guard let flag = msg.word(), msg.word() != nil else { reply.put(4); return }
            reclaim = flag != 0
        }
        reply.put(0)
        reply.text(msg.packet.bytes.span.extracting(cookie))
        // SwiftBSD has no exported file systems. In particular a local
        // getfh is not authorization for a remote record-lock operation.
        reply.put(now < graceUntil && !reclaim ? 4 : 7) // denied_grace_period / stale_fh
    }
}

extension NetworkStack {
    mutating func rpcLoopback(_ port: UInt16) -> ResultCode {
        let opened = open(type: 2, protocolNumber: 17, uid: 0)
        guard case .value(let number) = opened else { return opened }
        let index = Int(number)
        for i in 0..<sockets.count {
            let local = NetworkAddress(ip: NetworkAddress.loopback, port: UInt64(1023 - i))
            if bind(index, local) == nil {
                sockets[index].peer = NetworkAddress(ip: NetworkAddress.loopback, port: UInt64(port))
                return opened
            }
        }
        release(index)
        return .error(48)
    }

    private var hasRPCBind: Bool {
        for i in 0..<sockets.count where sockets[i].proto == 17 && !sockets[i].ipv6 {
            let local = sockets[i].local
            if local.port == 111 && (local.ip == 0 || local.ip == NetworkAddress.loopback) { return true }
        }
        return false
    }

    private mutating func beginNLM(_ r: UserFrame, tid: UInt64, now: UInt64) -> ResultCode? {
        let count = Int32(truncatingIfNeeded: r.x2)
        guard (1...256).contains(count), hasRPCBind else { return .error(22) }
        guard count == 1 else { return .error(45) }
        var endpoint = LocalNLM.Endpoint()
        if let e = endpoint.read(r.x3) { return .error(e) }
        guard let port = endpoint.port else { return .error(22) }
        let listener = open(type: 2, protocolNumber: 17, uid: 0)
        guard case .value(let slot) = listener else { return listener }
        let server = Int(slot)
        if let e = bind(server, NetworkAddress(ip: NetworkAddress.loopback, port: UInt64(port))) {
            release(server)
            return .error(e)
        }
        let control = rpcLoopback(111)
        guard case .value(let n) = control else { release(server); return control }
        let client = Int(n)
        let grace = UInt64(max(0, Int32(truncatingIfNeeded: r.x1)))
        let (ticks, overflow) = grace.multipliedReportingOverflow(by: SystemInfo.frequency)
        let (until, wraps) = now.addingReportingOverflow(ticks)
        var state = LocalNLM(tid: tid, client: client, server: server, endpoint: endpoint,
                             graceUntil: overflow || wraps ? .max : until, xid: UInt32(truncatingIfNeeded: cpu_random()))
        state.request(&sockets[client])
        manager = state
        return nil
    }

    mutating func stopNLM(_ tid: UInt64) -> Bool {
        guard let state = manager, tid == state.tid else { return false }
        // Discard any pending packet before releasing both private ports.
        sockets[state.client].outgoing.count = 0
        sockets[state.server].outgoing.count = 0
        release(state.client)
        release(state.server)
        manager = nil
        return state.ready
    }

    mutating func runNLM(_ r: UserFrame, tid: UInt64, now: UInt64, timeout: inout UInt64?) -> ResultCode? {
        guard var state = manager else {
            guard MACInterface.allows(loop: true) else { return .error(1) }
            if let error = beginNLM(r, tid: tid, now: now) { return error }
            timeout = now &+ 25 &* SystemInfo.frequency
            return nil
        }
        guard state.tid == tid else { return .error(1) }
        guard driver.online && MACInterface.allows(loop: true) else { _ = stopNLM(tid); return .error(50) }
        if state.ready {
            if sockets[state.server].readable && sockets[state.server].writable {
                state.serve(&sockets[state.server], now: now)
                if sockets[state.server].readable { timeout = now }
                else { timeout = nil }
            } else { timeout = nil }
            return nil
        }
        if let deadline = timeout, deadline <= now { _ = stopNLM(tid); return .error(22) }
        while sockets[state.client].readable && sockets[state.client].writable {
            guard state.advance(&sockets[state.client]) else { _ = stopNLM(tid); return .error(22) }
            manager = state
            if state.ready {
                // Wake once immediately in case a request arrived while
                // the status monitor handshake was completing.
                timeout = now
                break
            }
        }
        return nil
    }
}
#endif
