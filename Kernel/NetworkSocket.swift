#if NETWORK
struct NetworkSocket {
    // A slot outlives its last descriptor only while draining queued output.
    enum TCP: Equatable { case idle, listening, loopback, connecting, connected, failed(UInt64) }
    struct Datagram {
        var source = NetworkAddress()
        var size = 0
        var timestamp: UInt64 = 0 // monotonic nanoseconds
        var arrived: (seconds: UInt64, nanos: UInt64)?
    }

    var proto: UInt8 = 0
    var ipv6 = false
    var portRange: UInt64 = 0
    var sendingFile = false
    var owner: UInt64 = 0
    var reusePort = false
    var noSignal = false
    var local = NetworkAddress()
    var peer = NetworkAddress()
    var ttl: UInt8 = 64
    var timestamp = false
    var monotonic = false
    var readClosed = false
    var writeClosed = false
    var detached = false
    var error: UInt64 = 0
    #if XFCE && PACKAGES
    // Hold an entire 16 KiB TLS record plus framing and authentication tag.
    var bytes = InlineArray<32768, UInt8>(repeating: 0)
    private var ahead = InlineArray<512, UInt64>(repeating: 0)
    #else
    var bytes = InlineArray<16384, UInt8>(repeating: 0)
    private var ahead = InlineArray<256, UInt64>(repeating: 0)
    #endif
    var head = 0
    var used = 0
    var messages = InlineArray<8, Datagram>(repeating: Datagram())
    var first = 0
    var queued = 0
    var outgoing = NetworkFrame()
    var retryAt: UInt64 = 0
    var attempts = 0

    var sctpPeeled = false
    var sctpEvents = false
    var sctpNoDelay = false
    var sctpReceiveInfo = false
    var tcp = TCP.idle
    var options = TCPOptions()
    var following = NetworkFrame()
    var followingSent = false
    var primarySent = false
    var keepAt: UInt64 = 0
    var keepSent: UInt64 = 0
    var keepRetry = false
    var drainUntil: UInt64 = 0
    var withheld = 0 // received loopback bytes held by the sender's TCP_NOPUSH
    var loopPeer: Int?
    var pending = InlineArray<4, Int>(repeating: 0)
    var pendingCount = 0
    var backlog = 0
    var connectingCall = false
    var sendNext: UInt32 = 0
    var receiveNext: UInt32 = 0
    var window = 0
    var maximumPayload = 536 // default IPv4 MSS without an advertised option
    var ackNeeded = false
    var duplicateACKs = 0
    private var aheadCount = 0
    private var pendingFIN: UInt32?
    var finSent = false
    var finReceived = false

    var available: Int { proto == 6 ? used - withheld : queued == 0 ? 0 : messages[first].size }
    var readable: Bool { proto == 6 ? available != 0 : queued != 0 }
    var writable: Bool {
        if writeClosed || sendingFile { return false }
        if proto != 6 { return outgoing.count == 0 }
        return tcp == .loopback ? window > 0 : tcp == .connected && sendSpace > 0
    }
    var stream: Bool { tcp == .connected || tcp == .loopback }
    var eof: Bool { readClosed || finReceived }
    var sourceIP: UInt64 { local.ip == 0 ? NetworkAddress.guest : local.ip }

    func poll(_ events: UInt16) -> UInt16 {
        if tcp == .listening { return pendingCount > 0 ? events & 0x41 : 0 }
        var ready: UInt16 = error == 0 ? 0 : 8
        if eof || readable || error != 0 { ready |= events & 0x41 }
        if eof { ready |= events & 0x4000 }
        if writable || error != 0 { ready |= events & 4 }
        if case .failed = tcp { ready |= 0x10 }
        if finReceived && finSent { ready |= 0x10 }
        return ready
    }

    mutating func enqueue(_ packet: NetworkFrame, from start: Int,
                          source: NetworkAddress, now: UInt64) {
        let n = packet.count - start
        guard !readClosed, queued < messages.count, n <= bytes.count - used else { return }
        if proto != 6 {
            // A later clock step must not change a queued packet's timestamp.
            messages[(first + queued) % messages.count] = Datagram(
                source: source, size: n, timestamp: now, arrived: SystemInfo.realtime)
            queued += 1
        }
        appendBytes(packet.bytes.span.extracting(start..<packet.count), offset: 0)
        used += n
    }

    // Split only at the ring boundary, avoiding a modulo for every byte.
    // The caller publishes the new length after all vectors succeed.
    mutating func appendBytes(_ source: Span<UInt8>, offset: Int) {
        let tail = (head + used + offset) % bytes.count
        let first = min(source.count, bytes.count - tail)
        for i in 0..<first { bytes[tail + i] = source[i] }
        for i in first..<source.count { bytes[i - first] = source[i] }
    }

    func readBytes(_ target: inout MutableSpan<UInt8>, offset: Int) {
        let start = (head + offset) % bytes.count
        let first = min(target.count, bytes.count - start)
        for i in 0..<first { target[i] = bytes[start + i] }
        for i in first..<target.count { target[i] = bytes[i - first] }
    }

    mutating func consume(_ length: Int) {
        let n = proto == 6 ? length : available
        head = (head + n) % bytes.count
        used -= n
        if proto != 6 {
            first = (first + 1) % messages.count
            queued -= 1
        } else if n > 0 && tcp == .connected {
            ackNeeded = true // advertise newly available receive space
        }
    }

    // Advertise no window scaling, timestamps or selective ACK extensions.
    func segment(_ packet: inout NetworkFrame, flags: UInt8, length: Int = 0, probe: Bool = false) {
        let p = NetworkFrame.transport
        let syn = flags & 2 != 0
        packet.count = p + (syn ? 24 : 20) + length
        packet.put(p, local.port)
        packet.put(p + 2, peer.port)
        packet.put(p + 4, UInt64(probe ? sendNext &- 1 : sendNext), 4)
        packet.put(p + 8, UInt64(receiveNext), 4)
        packet.bytes[p + 12] = syn ? 0x60 : 0x50
        packet.bytes[p + 13] = flags
        packet.put(p + 14, UInt64(bytes.count - used))
        packet.put(p + 18, 0)
        if syn { packet.put(p + 20, 0x0204_05b4, 4) } // MSS 1460
        packet.finish(from: sourceIP, to: peer.ip, proto: 6, ttl: ttl)
    }

    mutating func queue(_ packet: consuming NetworkFrame, advance: Int = 0) {
        outgoing = packet
        primarySent = false
        attempts = 0
        retryAt = 0
        sendNext &+= UInt32(advance)
    }

    mutating func fail(_ reason: UInt64) {
        error = reason
        outgoing.count = 0
        following.count = 0
        followingSent = false
        primarySent = false
        ackNeeded = false
        if proto == 6 {
            tcp = .failed(reason)
            readClosed = true
            writeClosed = true
        }
    }

    // Inspect options only in the SYN+ACK. The frame validator already
    // proved the range is contained in the TCP header.
    private func peerMSS(_ packet: NetworkFrame, _ start: Int, _ end: Int) -> Int? {
        var offset = start
        var mss = 536
        while offset < end {
            let kind = packet.bytes[offset]
            if kind == 0 { break }
            if kind == 1 { offset += 1; continue }
            guard offset + 2 <= end else { return nil }
            let length = Int(packet.bytes[offset + 1])
            guard length >= 2, offset + length <= end else { return nil }
            if kind == 2 {
                guard length == 4 else { return nil }
                mss = min(1460, Int(packet.get(offset + 2)))
                guard mss > 0 else { return nil }
            }
            offset += length
        }
        return mss
    }

    mutating func receiveTCP(_ packet: NetworkFrame, at p: Int) {
        let seq = UInt32(packet.get(p + 4, 4))
        let ack = UInt32(packet.get(p + 8, 4))
        let flags = packet.bytes[p + 13]
        guard flags & 3 != 3 else { return } // net.inet.tcp.drop_synfin
        let start = p + Int(packet.bytes[p + 12] >> 4) * 4
        let size = packet.count - start
        let advertised = Int(packet.get(p + 14))
        if tcp == .connecting {
            guard flags & 16 != 0, ack == sendNext else { return }
            if flags & 4 != 0 { fail(61); return }
            guard flags & 3 == 2, size == 0, let mss = peerMSS(packet, p + 20, start) else { return }
            maximumPayload = mss
            tcp = .connected
            window = advertised
            outgoing.count = 0
            receiveNext = seq &+ 1
            ackNeeded = true
            return
        }
        guard tcp == .connected else { return }
        let delta = Int(Int32(bitPattern: seq &- receiveNext))
        let finish = flags & 1 != 0
        if delta == 0 {
            if flags & 4 != 0 { fail(54); return }
            guard flags & 0x12 == 0x10, acknowledge(ack, window: advertised) else { return }
        } else {
            // Out-of-order traffic cannot reset the connection, advance
            // the send window or acknowledge bytes not yet transmitted.
            ackNeeded = true
            guard flags & 0x16 == 0x10, Int32(bitPattern: ack &- sendNext) <= 0,
                  delta < bytes.count - used, delta + size + (finish ? 1 : 0) > 0 else { return }
        }
        guard size > 0 || finish else { return }
        ackNeeded = true
        guard !finReceived else { return }
        receiveData(packet, start: start, delta: delta, finish: finish)
    }

    // The ring tail is RCV.NXT. Reading moves head and reduces used by
    // the same amount, so uncommitted positions stay fixed. One presence
    // bit per ring byte handles arbitrary gaps, overlaps and sequence wrap
    // without allocating packet objects or exposing a hole to read/poll.
    private mutating func receiveData(_ packet: NetworkFrame, start: Int, delta: Int, finish: Bool) {
        let free = bytes.count - used
        let end = delta + packet.count - start
        if finish && pendingFIN == nil && end >= 0 && end <= free {
            pendingFIN = receiveNext &+ UInt32(end)
        }
        let limit = pendingFIN.map { Int($0 &- receiveNext) } ?? free
        let lower = max(0, delta)
        let upper = min(end, min(free, limit))
        var committed = 0
        if lower == 0 && aheadCount == 0 {
            // Normal arrival, or a retransmission overlapping the prefix.
            // No per-byte bitmap work on this path.
            committed = upper
            if !readClosed && committed > 0 {
                let begin = start - delta
                appendBytes(packet.bytes.span.extracting(begin..<(begin + committed)), offset: 0)
            }
        } else if lower < upper {
            let tail = head + used
            for i in lower..<upper {
                let slot = (tail + i) % bytes.count
                let bit: UInt64 = 1 << (slot & 63)
                if ahead[slot >> 6] & bit == 0 {
                    bytes[slot] = packet.bytes[start + i - delta]
                    ahead[slot >> 6] |= bit
                    aheadCount += 1
                }
            }
            // Keep the first copy of overlapping bytes. A FIN is not
            // visible until the last preceding byte is contiguous.
            while aheadCount > 0 && committed < limit {
                let slot = (tail + committed) % bytes.count
                let bit: UInt64 = 1 << (slot & 63)
                guard ahead[slot >> 6] & bit != 0 else { break }
                ahead[slot >> 6] &= ~bit
                aheadCount -= 1
                committed += 1
            }
        }
        if readClosed { head = (head + committed) % bytes.count }
        else { used += committed }
        receiveNext &+= UInt32(committed)
        if pendingFIN == receiveNext {
            receiveNext &+= 1
            finReceived = true
        }
        // Preserve duplicate ACKs across a batched receive. The first
        // ACK may also cover earlier data received in this batch.
        duplicateACKs = delta > 0 ? min(4, duplicateACKs + 1) : 0
    }

    mutating func finishWrite() {
        writeClosed = true
        guard proto == 6, tcp == .connected, !finSent else { return }
        flushTCP()
        guard outgoing.count == 0, following.count == 0 else { return }
        var packet = NetworkFrame()
        segment(&packet, flags: 0x11) // FIN + ACK
        finSent = true
        queue(packet, advance: 1)
    }
}
#endif
