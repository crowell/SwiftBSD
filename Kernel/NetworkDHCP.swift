#if NETWORK
// Initial DHCPv4 configuration before starting user processes. Work only on
// the driver's private frame copies. No user sockets or packet queues exist
// yet, so unrelated traffic can be discarded during this bounded exchange.
struct NetworkDHCP {
    struct Lease: Equatable {
        let address: UInt64
        let server: UInt64
        let mask: UInt64
        let router: UInt64
        let dns: UInt64
    }

    let mac: UInt64
    let transaction: UInt32
    private static let broadcast: UInt64 = 0xffff_ffff_ffff
    private static let cookie: UInt64 = 0x6382_5363

    // RFC 2131 SELECTING. Broadcast both messages, with ciaddr zero, and
    // request a broadcast reply as the interface does not own an IP yet.
    func request(_ offer: Lease?) -> NetworkFrame {
        var frame = NetworkFrame()
        frame.ethernet(from: mac, to: Self.broadcast)
        let udp = NetworkFrame.transport
        let boot = udp + 8
        frame.count = boot + 300
        frame.put(udp, 68)
        frame.put(udp + 2, 67)
        frame.put(udp + 4, UInt64(frame.count - udp))
        frame.put(boot, 0x0101_0600, 4)
        frame.put(boot + 4, UInt64(transaction), 4)
        frame.put(boot + 10, 0x8000)
        frame.put(boot + 28, mac, 6)
        frame.put(boot + 236, Self.cookie, 4)
        var i = boot + 240
        frame.put(i, 0x3501) // DHCP message type
        frame.bytes[i + 2] = offer == nil ? 1 : 3
        i += 3
        frame.put(i, 0x3d07) // Ethernet client identifier
        frame.bytes[i + 2] = 1
        frame.put(i + 3, mac, 6)
        i += 9
        if let offer {
            frame.put(i, 0x3204)
            frame.put(i + 2, offer.address, 4)
            frame.put(i + 6, 0x3604)
            frame.put(i + 8, offer.server, 4)
            i += 12
        }
        frame.put(i, 0x3704) // Parameter list: netmask, router, DNS, lease time
        frame.put(i + 2, 0x0103_0633, 4)
        frame.bytes[i + 6] = 255
        frame.finish(from: 0, to: 0xffff_ffff, proto: 17)
        return frame
    }

    private static func host(_ ip: UInt64) -> Bool {
        ip >= 0x0100_0000 && ip < 0xe000_0000 && ip >> 24 != 127
    }

    // Match exactly the BOOTREPLY for this client and exchange. Check the
    // offered address and selected server again on the final ACK. Never
    // install a partial set of parameters from an unacknowledged offer.
    func reply(_ frame: inout NetworkFrame, offer: Lease?) -> Lease? {
        guard frame.count >= 14, frame.get(12) == 0x0800,
              frame.get(0, 6) == mac || frame.get(0, 6) == Self.broadcast,
              frame.get(6, 6) != 0, frame.get(6, 6) != mac, frame.bytes[6] & 1 == 0,
              let udp = frame.validateIPv4(), frame.bytes[23] == 17,
              Self.host(frame.get(26, 4)), frame.get(udp) == 67, frame.get(udp + 2) == 68
        else { return nil }
        let boot = udp + 8
        guard frame.count >= boot + 240, frame.get(boot, 3) == 0x0201_06,
              frame.get(boot + 4, 4) == transaction, frame.get(boot + 28, 6) == mac,
              frame.get(boot + 236, 4) == Self.cookie else { return nil }
        let address = frame.get(boot + 16, 4)
        let destination = frame.get(30, 4)
        guard Self.host(address), destination == 0xffff_ffff || destination == address,
              offer == nil || offer?.address == address else { return nil }

        var server: UInt64?, router: UInt64?, mask: UInt64?, dns: UInt64?
        var message: UInt8?
        var duration: UInt64?
        var i = boot + 240
        while i < frame.count {
            let tag = frame.bytes[i]
            if tag == 255 { break }
            i += 1
            if tag == 0 { continue }
            guard i < frame.count else { return nil }
            let n = Int(frame.bytes[i])
            i += 1
            guard n <= frame.count - i else { return nil }
            switch tag {
            case 53:
                guard n == 1, message == nil else { return nil }
                message = frame.bytes[i]
            case 54:
                guard n == 4, server == nil else { return nil }
                server = frame.get(i, 4)
            case 51:
                guard n == 4, duration == nil else { return nil }
                duration = frame.get(i, 4)
            case 1:
                guard n == 4, mask == nil else { return nil }
                mask = frame.get(i, 4)
            case 3, 6:
                guard n >= 4, n % 4 == 0 else { return nil }
                if tag == 3 {
                    if router == nil { router = frame.get(i, 4) }
                } else if dns == nil { dns = frame.get(i, 4) }
            default: break
            }
            i += n
        }
        guard i < frame.count, message == (offer == nil ? 2 : 5),
              let server, Self.host(server), server != address,
              offer == nil || offer?.server == server,
              let duration, duration != 0,
              let mask = mask ?? offer?.mask, mask != 0,
              let router = router ?? offer?.router, Self.host(router), router != address,
              let dns = dns ?? offer?.dns, Self.host(dns), dns != address
        else { return nil }
        // Require contiguous network bits and two distinct usable hosts.
        let hosts = 0xffff_ffff ^ mask
        let subnet = address & mask
        let broadcast = subnet | hosts
        guard hosts >= 3, hosts & (hosts + 1) == 0,
              router & mask == subnet, address != subnet, address != broadcast,
              router != subnet, router != broadcast, dns != subnet, dns != broadcast,
              server != subnet, server != broadcast else { return nil }
        return Lease(address: address, server: server, mask: mask, router: router, dns: dns)
    }

    // A DHCP-less SLiRP configuration uses a synthetic MAC derived from
    // the gateway address. Never assume the default address on a silent LAN.
    func gatewayReply(_ frame: NetworkFrame) -> Bool {
        let gateway: UInt64 = 0x5255_0a00_0202
        return frame.count >= 42 && frame.get(0, 6) == mac && frame.get(6, 6) == gateway &&
            frame.get(12) == 0x0806 && frame.get(14, 6) == 0x0001_0800_0604 &&
            frame.get(20) == 2 && frame.get(22, 6) == gateway && frame.get(28, 4) == 0x0a00_0202 &&
            frame.get(32, 6) == mac && frame.get(38, 4) == 0x0a00_020f
    }

    // Boot runs with timer preemption off. The iteration bound also covers
    // a stalled clock. Check the deadline even under continuous frame input.
    private func exchange(_ request: NetworkFrame, driver: inout NetworkDriver,
                          clock: () -> UInt64?, timeout: UInt64,
                          accept: (inout NetworkFrame) -> Bool) -> Bool {
        guard let start = clock(), driver.transmit(request) else { return false }
        var packet = NetworkFrame()
        for _ in 0..<4_000_000 {
            guard driver.online, let now = clock(), now &- start < timeout else { break }
            if driver.receive(&packet) {
                driver.replenish()
                if accept(&packet) { return true }
            } else {
                #if VIRTIO
                virtio_pause()
                #endif
            }
        }
        return false
    }

    func acquire(_ driver: inout NetworkDriver, clock: () -> UInt64?) -> Lease? {
        var offer: Lease?
        let discover = request(nil)
        // QEMU e1000 can defer reception for a second after enabling RX.
        // Retry at 600 and 1200 ms, returning immediately on a valid reply.
        for _ in 0..<3 {
            if exchange(discover, driver: &driver, clock: clock, timeout: 600_000_000, accept: {
                offer = reply(&$0, offer: nil)
                return offer != nil
            }) { break }
        }
        guard let offer else {
            var arp = NetworkFrame()
            arp.arp(mac, to: 0x0a00_0202)
            guard exchange(arp, driver: &driver, clock: clock, timeout: 200_000_000,
                           accept: { gatewayReply($0) }) else { return nil }
            return Lease(address: 0x0a00_020f, server: 0x0a00_0202, mask: 0xffff_ff00,
                         router: 0x0a00_0202, dns: 0x0a00_0203)
        }
        let select = request(offer)
        for _ in 0..<2 {
            var lease: Lease?
            if exchange(select, driver: &driver, clock: clock, timeout: 300_000_000, accept: {
                lease = reply(&$0, offer: offer)
                return lease != nil
            }) { return lease }
        }
        return nil
    }
}
#endif
