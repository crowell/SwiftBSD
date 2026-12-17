#if NETWORK
// TCP loopback short-circuits the wire. Only an explicit 127.0.0.1 dial
// can allocate a child. Nothing from the receive queue can reach a listener.
// A pending child owns a slot until accepted or the listener is closed.
extension NetworkStack {
    mutating func listen(_ index: Int, backlog: Int32) -> ResultCode {
        guard sockets[index].proto == 6 else { return .error(45) }
        guard sockets[index].tcp == .idle || sockets[index].tcp == .listening else { return .error(22) }
        let local = sockets[index].local
        guard local.ip == 0 || local.ip == NetworkAddress.loopback else { return .error(49) }
        if local.port == 0 {
            if let error = bind(index, NetworkAddress(ip: NetworkAddress.loopback)) { return .error(error) }
        }
        // Restrict wildcard binds to loopback, including getsockname().
        let limit = sockets[index].pending.count
        sockets[index].local.ip = NetworkAddress.loopback
        sockets[index].backlog = backlog < 0 ? limit : min(limit, max(1, Int(backlog)))
        sockets[index].tcp = .listening
        return .value(0)
    }

    mutating func connectLocal(_ client: Int, to address: NetworkAddress) -> ResultCode {
        guard address.ip == NetworkAddress.loopback else { return .error(61) }
        let source = NetworkAddress(ip: NetworkAddress.loopback, port: sockets[client].local.port)
        guard source != address else { return .error(48) }
        var ready: Int?
        var free: Int?
        for i in 0..<sockets.count {
            if sockets[i].proto == 0 { free = i; continue }
            if sockets[i].proto != 6 { continue }
            if sockets[i].local == source && sockets[i].peer == address { return .error(48) }
            if sockets[i].tcp == .listening && sockets[i].local == address &&
               sockets[i].pendingCount < sockets[i].backlog { ready = i }
        }
        guard let listener = ready else { return .error(61) }
        guard let child = free else { return .error(55) }
        let owner = sockets[listener].owner
        let reuse = sockets[listener].reusePort
        let position = sockets[listener].pendingCount

        sockets[child] = NetworkSocket()
        sockets[child].proto = 6
        sockets[child].owner = owner
        sockets[child].reusePort = reuse
        sockets[child].attach(local: address, peer: source, index: client)
        sockets[client].attach(local: source, peer: address, index: child)
        sockets[listener].pending[position] = child
        sockets[listener].pendingCount += 1
        return .value(0)
    }

    mutating func accept(_ r: UserFrame, index: Int) -> ResultCode {
        guard sockets[index].tcp == .listening else { return .error(22) }
        if r.x8 == 541 && r.x3 & 0x8fff_ffff != 0 { return .error(22) }
        let count = sockets[index].pendingCount
        guard count > 0 else { return .error(35) }
        let child = sockets[index].pending[0]
        if r.x1 != 0 && !sockets[child].peer.store(r.x1, length: r.x2, fullLength: true) {
            return .error(14)
        }
        for i in 1..<count {
            let next = sockets[index].pending[i]
            sockets[index].pending[i - 1] = next
        }
        sockets[index].pendingCount -= 1
        return .value(UInt64(child)) // descriptor installation belongs to Filesystem
    }

    // Revoke both directions before reusing any index, including a client
    // that closes after connecting but before the server calls accept().
    mutating func closeLocal(_ index: Int) {
        if sockets[index].tcp == .listening {
            for i in 0..<sockets[index].pendingCount {
                let child = sockets[index].pending[i]
                if let client = sockets[child].loopPeer {
                    sockets[client].loopPeer = nil
                    sockets[client].fail(54) // ECONNRESET
                }
                sockets[child].proto = 0
            }
        } else if let peer = sockets[index].loopPeer {
            sockets[peer].loopPeer = nil
            sockets[peer].finReceived = true
            sockets[peer].writeClosed = true
        }
        sockets[index].proto = 0
    }

    mutating func updateLocalWindow(_ index: Int) {
        if let peer = sockets[index].loopPeer {
            let free = sockets[index].bytes.count - sockets[index].used
            sockets[peer].window = free
        }
    }

    mutating func writeLocal(_ index: Int, io: NetworkIO) -> ResultCode {
        guard let peer = sockets[index].loopPeer else { return .error(32) }
        if io.name != 0 { return .error(56) }
        if io.size == 0 { return .value(0) }
        guard MACInterface.allows(loop: true) else { return .error(1) }
        let result = sockets[peer].append(io)
        updateLocalWindow(peer)
        return result
    }
}

private extension NetworkSocket {
    mutating func attach(local: NetworkAddress, peer: NetworkAddress, index: Int) {
        self.local = local
        self.peer = peer
        loopPeer = index
        tcp = .loopback
        window = bytes.count
    }

    // Copy into unused ring storage. Publish the length only after every
    // source range has been read, including an iovec crossing the ring end.
    mutating func append(_ io: NetworkIO) -> ResultCode {
        let n = min(Int(io.size), bytes.count - used)
        guard n > 0 else { return .error(35) }
        var copied = 0
        for i in 0..<io.count {
            let vector = io.vectors[i]
            let length = min(Int(vector.size), n - copied)
            if length == 0 { continue }
            guard UserSpace.read(vector.address, UInt64(length), { source -> Void in
                for j in 0..<length { bytes[(head + used + copied + j) % bytes.count] = source[j] }
            }) != nil else { return .error(14) }
            copied += length
        }
        if !readClosed { used += copied }
        return .value(UInt64(copied))
    }
}
#endif
