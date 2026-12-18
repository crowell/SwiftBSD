#if NETWORK
// TCP loopback short-circuits the wire. Only a dial to 127.0.0.1 or ::1
// can allocate a child. Nothing from the receive queue can reach a listener.
// A pending child owns a slot until accepted or the listener is closed.
extension NetworkStack {
    private func canQueueDatagram(_ index: Int, _ size: Int) -> Bool {
        !sockets[index].readClosed && sockets[index].queued < sockets[index].messages.count &&
            size <= sockets[index].bytes.count - sockets[index].used
    }

    mutating func sendLoopbackUDP(_ index: Int, io: borrowing NetworkIO, target: NetworkAddress) -> ResultCode {
        guard target.port != 0 else { return .error(39) }
        guard MACInterface.allows(loop: true) else { return .error(1) }
        guard sockets[index].local.ip == 0 || sockets[index].local.ip == target.ip else { return .error(49) }
        guard io.size <= 9216 else { return .error(40) }
        guard sockets[index].writable else { return .error(35) }
        let source = NetworkAddress(ip: target.ip, port: sockets[index].local.port)
        let recipient = udpReceiver(target, from: source, ipv6: sockets[index].ipv6)
        let length = Int(io.size)
        let receiver = recipient.flatMap { canQueueDatagram($0, length) ? $0 : nil }
        // Even a dropped datagram must validate the entire input. Publish
        // only after every iovec succeeds, including on a self-send.
        var offset = 0
        for i in 0..<io.count where io.vectors[i].size != 0 {
            let vector = io.vectors[i]
            guard UserSpace.read(vector.address, vector.size, { bytes -> Void in
                if let receiver { sockets[receiver].appendBytes(bytes, offset: offset) }
            }) != nil else { return .error(14) }
            offset += Int(vector.size)
        }
        if let receiver {
            let tail = (sockets[receiver].first + sockets[receiver].queued) % sockets[receiver].messages.count
            sockets[receiver].messages[tail] = NetworkSocket.Datagram(
                source: source, size: length, timestamp: Network.timestamp ?? 0, arrived: SystemInfo.realtime)
            sockets[receiver].used += length
            sockets[receiver].queued += 1
        }
        return .value(io.size)
    }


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
        for i in 0..<sockets.count where sockets[i].proto == 6 && sockets[i].ipv6 == sockets[client].ipv6 {
            if sockets[i].local == source && sockets[i].peer == address { return .error(48) }
            if sockets[i].tcp == .listening && sockets[i].local == address &&
               sockets[i].pendingCount < sockets[i].backlog { ready = i }
        }
        guard let listener = ready else { return .error(61) }
        let owner = sockets[listener].owner
        guard let child = allocate(6, uid: owner) else { return .error(55) }
        let noSignal = sockets[listener].noSignal
        let options = sockets[listener].options
        let reuse = sockets[listener].reusePort
        let position = sockets[listener].pendingCount

        sockets[child].ipv6 = sockets[listener].ipv6
        sockets[child].noSignal = noSignal
        sockets[child].options = options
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
        if r.x1 != 0 && !sockets[child].peer.store(r.x1, length: r.x2, fullLength: true, ipv6: sockets[child].ipv6) {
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
                reclaim(child)
            }
        } else if let peer = sockets[index].loopPeer {
            sockets[peer].loopPeer = nil
            sockets[peer].withheld = 0
            sockets[peer].finReceived = true
            sockets[peer].writeClosed = true
        }
        reclaim(index)
    }

    mutating func updateLocalWindow(_ index: Int) {
        if let peer = sockets[index].loopPeer {
            let free = sockets[index].bytes.count - sockets[index].used
            sockets[peer].window = free
        }
    }

    mutating func sendFile(_ index: Int, _ bytes: Span<UInt8>) -> ResultCode {
        guard available(index) else { return .error(50) }
        if sockets[index].error != 0 {
            defer { sockets[index].error = 0 }
            return .error(sockets[index].error)
        }
        guard sockets[index].stream, !sockets[index].writeClosed else { return .error(32) }
        guard MACInterface.allows(loop: sockets[index].tcp == .loopback) else { return .error(1) }
        guard !bytes.isEmpty else { return .value(0) }
        if sockets[index].tcp == .connected { return sockets[index].writeTCP(bytes) }
        guard let peer = sockets[index].loopPeer else { return .error(32) }
        let count = min(bytes.count, sockets[peer].bytes.count - sockets[peer].used)
        guard count > 0 else { return .error(35) }
        let noPush = sockets[index].options.noPush
        sockets[peer].appendBytes(bytes.extracting(0..<count), offset: 0)
        sockets[peer].publish(count, noPush: noPush)
        updateLocalWindow(peer)
        return .value(UInt64(count))
    }

    mutating func writeLocal(_ index: Int, io: NetworkIO) -> ResultCode {
        guard let peer = sockets[index].loopPeer else { return .error(32) }
        if io.name != 0 { return .error(56) }
        if io.size == 0 { return .value(0) }
        guard MACInterface.allows(loop: true) else { return .error(1) }
        let noPush = sockets[index].options.noPush
        let result = sockets[peer].append(io, noPush: noPush)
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
        maximumPayload = 1460
        window = bytes.count
    }

    // Copy into unused ring storage. Publish the length only after every
    // source range has been read, including an iovec crossing the ring end.
    mutating func append(_ io: NetworkIO, noPush: Bool) -> ResultCode {
        let n = min(Int(io.size), bytes.count - used)
        guard n > 0 else { return .error(35) }
        var copied = 0
        for i in 0..<io.count {
            let vector = io.vectors[i]
            let length = min(Int(vector.size), n - copied)
            if length == 0 { continue }
            guard UserSpace.read(vector.address, UInt64(length), { source -> Void in
                appendBytes(source, offset: copied)
            }) != nil else { return .error(14) }
            copied += length
        }
        publish(copied, noPush: noPush)
        return .value(UInt64(copied))
    }

    mutating func publish(_ copied: Int, noPush: Bool) {
        if !readClosed {
            used += copied
            // Full segments can be delivered even while TCP_NOPUSH is set.
            // Never hide the entire receive window from the peer.
            withheld = noPush && used < bytes.count ? (withheld + copied) % maximumPayload : 0
        }
    }
}
#endif
