#if NETWORK
extension NetworkSocket {
    struct TCPOptions {
        var noDelay = false
        var noPush = false
        var keepAlive = false
        var idle: UInt64 = 7200
        var interval: UInt64 = 75
        var count: UInt64 = 8
    }

    // The first segment owns the retry timer. The second can be waiting
    // for more bytes (TCP_NOPUSH), waiting for an ACK (Nagle), or already
    // on the wire. Never count unsent bytes in the next sequence number.
    private static let header = NetworkFrame.transport + 20
    private var inFlight: Int { max(0, outgoing.count - Self.header) }
    private var buffered: Int { max(0, following.count - Self.header) }
    var drained: Bool { outgoing.count == 0 && following.count == 0 && !ackNeeded }

    var sendSpace: Int {
        if followingSent { return 0 }
        return max(0, min(maximumPayload, window - inFlight) - buffered)
    }

    private var ready: Bool {
        buffered > 0 && !followingSent &&
            (!options.noPush || writeClosed || buffered >= maximumPayload || buffered >= window)
    }

    mutating func writeTCP(_ bytes: Span<UInt8>) -> ResultCode {
        let n = min(bytes.count, sendSpace)
        guard n > 0 else { return .error(35) }
        let start = Self.header + buffered
        for i in 0..<n { following.bytes[start + i] = bytes[i] }
        following.count = start + n
        flushTCP()
        return .value(UInt64(n))
    }

    mutating func writeTCP(_ io: NetworkIO) -> ResultCode {
        if io.size == 0 { return .value(0) }
        let n = min(Int(io.size), sendSpace)
        guard n > 0 else { return .error(35) }
        let offset = Self.header + buffered
        let saved = following.count
        following.count = offset + n
        guard io.copyIn(&following, at: offset) else {
            // A faulting vector can only touch the unpublished suffix.
            following.count = saved
            return .error(14)
        }
        flushTCP()
        return .value(UInt64(n))
    }

    mutating func flushTCP() {
        guard outgoing.count == 0, ready, window > 0 else { return }
        let n = min(buffered, window)
        var packet = following
        let remaining = buffered - n
        // A peer may have shrunk its advertised window since write().
        for i in 0..<remaining {
            following.bytes[Self.header + i] = following.bytes[Self.header + n + i]
        }
        following.count = remaining == 0 ? 0 : Self.header + remaining
        segment(&packet, flags: 0x18, length: n)
        queue(packet, advance: n)
    }

    // A full segment can follow an unacknowledged write. Only TCP_NODELAY
    // allows a short one to do so. TCP_NOPUSH takes precedence over both.
    var canFollow: Bool {
        primarySent && outgoing.count != 0 && ready && inFlight + buffered <= window &&
            (options.noDelay || buffered == maximumPayload)
    }

    mutating func sendFollowing(_ mac: UInt64, driver: inout NetworkDriver) {
        var packet = following
        let n = buffered
        segment(&packet, flags: 0x18, length: n)
        packet.ethernet(from: driver.mac, to: mac)
        if driver.transmit(packet) {
            following = packet
            followingSent = true
            sendNext &+= UInt32(n)
        }
    }

    mutating func acknowledge(_ ack: UInt32, window advertised: Int) -> Bool {
        let seq = NetworkFrame.transport + 4
        if ack == sendNext {
            outgoing.count = 0
            primarySent = false
            if followingSent {
                following.count = 0
                followingSent = false
            }
        } else if followingSent && ack == following.get(seq, 4) {
            // ACK of just the first segment. Preserve the second for
            // retransmission, with its original sequence number.
            outgoing = following
            following.count = 0
            followingSent = false
            attempts = 1
        } else if outgoing.count == 0 || ack != outgoing.get(seq, 4) {
            return false
        }
        window = advertised
        if advertised > 0 { drainUntil = 0 }
        keepAt = 0
        return true
    }

    // FreeBSD enables net.inet.tcp.always_keepalive by default. SO_KEEPALIVE
    // remains independently observable and is inherited by accepted sockets.
    // An idle probe is an ACK one byte before SND.UNA. It consumes no
    // sequence space and the peer's ACK restarts the idle interval.
    mutating func serviceKeepalive(now: UInt64, mac: UInt64?, driver: inout NetworkDriver) {
        guard keepSent < options.count else { fail(60); return }
        var sent = false
        if let mac {
            var packet = NetworkFrame()
            segment(&packet, flags: 0x10, probe: true)
            packet.ethernet(from: driver.mac, to: mac)
            sent = driver.transmit(packet)
        }
        // A long-idle connection often needs a fresh ARP lookup. Give it
        // a retry before charging the probe, but also bound missing ARP.
        if !sent && !keepRetry {
            keepRetry = true
            keepAt = now &+ 250_000_000
            return
        }
        keepRetry = false
        keepSent += 1
        let seconds = stalled ? 1 : options.interval
        keepAt = now &+ seconds * 1_000_000_000
    }

    private var stalled: Bool { following.count != 0 && window == 0 && outgoing.count == 0 }

    mutating func keepaliveDue(now: UInt64) -> Bool {
        guard tcp == .connected, !finSent, !finReceived || stalled, outgoing.count == 0 else { return false }
        if keepAt == 0 {
            keepRetry = false
            keepSent = 0
            let seconds = stalled ? 1 : options.idle
            keepAt = now &+ seconds * 1_000_000_000
        }
        return now >= keepAt
    }

    // A peer may repeatedly acknowledge probes while advertising a zero
    // window. Never pin a detached slot indefinitely with unsent bytes.
    mutating func drainExpired(now: UInt64) -> Bool {
        guard detached && stalled else { return false }
        if drainUntil == 0 { drainUntil = now &+ 10_000_000_000 }
        return now >= drainUntil
    }
}
#endif
