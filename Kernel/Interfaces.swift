#if NETWORK && INTERFACES
// The read-only FreeBSD interface control plane. Capture the live NIC
// state at request time. No guest pointers or DMA buffers survive a call.
private extension Span where Element == UInt8 {
    func native(_ start: Int, _ size: Int = 4) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<size { value |= UInt64(self[start + i]) << (8 * i) }
        return value
    }
}

private extension MutableSpan where Element == UInt8 {
    mutating func native(_ start: Int, _ value: UInt64, _ size: Int = 4) {
        for i in 0..<size { self[start + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

enum Interfaces {
    private struct Link {
        let index: UInt64
        let ip: UInt32
        let mac: UInt64
        var loop: Bool { index == 1 }
        var flags: UInt64 { loop ? 0x49 : 0x843 } // UP, RUNNING, LOOPBACK or BROADCAST|SIMPLEX
        var mtu: UInt64 { UInt64(Network.interfaceMTU) }
        var mask: UInt32 { loop ? 0xff00_0000 : Network.interfaceMask }
        var broadcast: UInt32 { ip | ~mask }

        init?(_ index: UInt64) {
            guard let address = Network.interfaceIPv4, index == 1 || index == 2 else { return nil }
            self.index = index
            ip = index == 1 ? UInt32(NetworkAddress.loopback) : address
            mac = index == 1 ? 0 : Network.interfaceMAC
        }

        static func index(_ bytes: Span<UInt8>) -> UInt64? {
            var end = 0
            while end < bytes.count && bytes[end] != 0 { end += 1 }
            guard end > 0, end < 16, end < bytes.count else { return nil }
            let name = bytes.extracting(0..<end)
            if name.equals("lo0") { return 1 }
            if name.equals("vtnet0") { return 2 }
            return nil
        }
    }

    // FreeBSD ifreq is a 16-byte name followed by a 16-byte union.
    static func ioctl(_ command: UInt64, _ address: UInt64) -> ResultCode {
        let request = command & 0xffff_ffff
        guard request & 0xffff_ff00 == 0xc020_6900 else { return .error(25) }
        guard let index = UserSpace.read(address, 32, { Link.index($0.extracting(0..<16)) })
        else { return .error(14) }
        guard let index, let link = Link(index) else { return .error(6) }
        let value: UInt64
        switch request & 255 {
        case 17: value = link.flags  // SIOCGIFFLAGS
        case 23, 31, 92: value = 0  // metric, offload capabilities, default FIB
        case 32: value = index
        case 51: value = link.mtu
        case 33, 35, 37: // address, broadcast, netmask
            if request & 255 == 35 && link.loop { return .error(49) }
            let ipv4 = request & 255 == 33 ? link.ip : (request & 255 == 35 ? link.broadcast : link.mask)
            value = 0x0210 | (UInt64(ipv4.byteSwapped) << 32)
        default: return .error(25)
        }
        return UserSpace.write(address + 16, 16) { bytes in
            bytes.native(0, value, 8)
            bytes.native(8, 0, 8)
        } ? .value(0) : .error(14)
    }

    // FreeBSD sys/netlink/route/{interface,ifaddrs}.h. A complete dump
    // of both fixed interfaces plus NLMSG_DONE fits in one datagram.
    private struct Reply {
        var bytes = InlineArray<512, UInt8>(repeating: 0)
        var count = 0

        mutating func set(_ start: Int, _ value: UInt64, _ n: Int = 4) {
            var span = bytes.mutableSpan
            span.native(start, value, n)
        }

        mutating func append(_ value: UInt64, _ n: Int = 4) {
            set(count, value, n)
            count += n
        }

        mutating func attribute(_ type: UInt64, _ value: UInt64, _ size: Int) {
            append(UInt64(4 + size), 2)
            append(type, 2)
            append(value, size)
            count = (count + 3) & ~3
        }

        mutating func name(_ text: String) {
            let value = text.utf8Span.span
            append(UInt64(5 + value.count), 2)
            append(3, 2) // IFLA_IFNAME or IFA_LABEL
            for i in 0..<value.count { append(UInt64(value[i]), 1) }
            append(0, 1)
            count = (count + 3) & ~3
        }

        mutating func header(_ type: UInt64, _ sequence: UInt64, _ port: UInt64, multi: Bool) {
            append(0) // filled in once the attributes have been encoded
            append(type, 2)
            append(multi ? 2 : 0, 2)
            append(sequence)
            append(port)
        }

        mutating func encode(_ link: Link, addresses: Bool) {
            if addresses {
                append(2, 1) // AF_INET
                append(UInt64(link.mask.nonzeroBitCount), 1)
                append(0, 1)
                append(link.loop ? 254 : 0, 1)
                append(link.index)
                attribute(1, UInt64(link.ip.byteSwapped), 4) // IFA_ADDRESS
                attribute(2, UInt64(link.ip.byteSwapped), 4) // IFA_LOCAL
                if !link.loop { attribute(4, UInt64(link.broadcast.byteSwapped), 4) }
                if link.loop { name("lo0") } else { name("vtnet0") }
                attribute(8, 0, 4) // IFA_FLAGS
            } else {
                append(0, 2)
                append(link.loop ? 24 : 6, 2) // IFT_LOOP or IFT_ETHER
                append(link.index)
                append(link.flags | 0x0100_0000) // IFF_LOWER_UP
                append(0)
                if link.loop { name("lo0") } else { name("vtnet0") }
                attribute(4, link.mtu, 4)
                attribute(16, 6, 1) // IFLA_OPERSTATE, IF_OPER_UP
                if !link.loop {
                    attribute(1, link.mac.byteSwapped >> 16, 6)
                    attribute(2, 0xffff_ffff_ffff, 6)
                }
            }
        }

        mutating func answer(_ request: Span<UInt8>, port: UInt64) -> UInt64? {
            guard request.count >= 16, request.native(0) == request.count else { return 22 }
            let type = request.native(4, 2)
            let flags = request.native(6, 2)
            let sequence = request.native(8)
            let dump = flags & 0x300 == 0x300
            guard flags & 1 != 0, flags & ~0x305 == 0, type == 18 || type == 22 else { return 45 }
            let addresses = type == 22 // RTM_GETADDR, otherwise RTM_GETLINK
            var pos = addresses ? 24 : 32
            guard request.count >= pos else { return 22 }
            let family = request[16]
            var index = request.native(20)
            while pos < request.count {
                guard request.count - pos >= 4 else { return 22 }
                let length = Int(request.native(pos, 2))
                guard length >= 4, length <= request.count - pos else { return 22 }
                guard !addresses, request.native(pos + 2, 2) == 3 else { return 45 }
                guard let id = Link.index(request.extracting((pos + 4)..<(pos + length))),
                      index == 0 || index == id else { return 6 }
                index = id
                pos += (length + 3) & ~3
            }
            guard pos == request.count, dump || index != 0 else { return 22 }
            for id: UInt64 in 1...2 where index == 0 || index == id {
                guard let link = Link(id), !addresses || family == 0 || family == 2 else { continue }
                let start = count
                header(addresses ? 20 : 16, sequence, port, multi: dump)
                encode(link, addresses: addresses)
                set(start, UInt64(count - start))
            }
            if dump {
                let start = count
                header(3, sequence, port, multi: true) // NLMSG_DONE
                append(0)
                set(start, 20)
            }
            return count == 0 ? 6 : nil
        }
    }

    private struct Control {
        var family: UInt64 = 0
        var port: UInt64 = 0
        var extendedAck = false
        var reply = Reply()

        mutating func send(_ io: NetworkIO) -> ResultCode {
            guard io.flags & ~0x20080 == 0 else { return .error(45) }
            guard reply.count == 0 else { return .error(55) }
            guard io.size <= 512 else { return .error(40) }
            if io.name != 0 {
                guard io.nameLength == 12 else { return .error(22) }
                guard let kernel = UserSpace.read(io.name, 12, {
                    $0[1] == 38 && $0.native(4, 8) == 0
                }) else { return .error(14) }
                guard kernel else { return .error(45) }
            }
            var packet = NetworkFrame()
            packet.count = Int(io.size)
            guard io.copyIn(&packet, at: 0) else { return .error(14) }
            var result = Reply()
            if let error = result.answer(packet.bytes.span.extracting(0..<packet.count), port: port) {
                return .error(error)
            }
            reply = result
            return .value(io.size)
        }

        mutating func receive(_ io: NetworkIO) -> ResultCode {
            guard io.flags & ~0x92 == 0 else { return .error(45) } // PEEK, TRUNC, DONTWAIT
            guard reply.count > 0 else { return .error(35) }
            let length = min(Int(io.size), reply.count)
            var offset = 0
            for i in 0..<io.count where offset < length {
                let part = io.vectors[i]
                let n = min(part.size, UInt64(length - offset))
                if n == 0 { continue }
                guard UserSpace.write(part.address, n, { bytes in
                    for j in 0..<bytes.count { bytes[j] = reply.bytes[offset + j] }
                }) else { return .error(14) }
                offset += Int(n)
            }
            if io.name != 0 && !storeAddress(io.name, io.nameLength, port: 0) { return .error(14) }
            if io.header != 0 && !UserSpace.write(io.header + 40, 8, {
                $0.native(0, 0) // no ancillary data
                $0.native(4, length < reply.count ? 0x10 : 0)
            }) { return .error(14) }
            let n = io.flags & 0x10 != 0 ? reply.count : length
            if io.flags & 2 == 0 { reply.count = 0 }
            return .value(UInt64(n))
        }

        func storeAddress(_ address: UInt64, _ length: UInt64, port: UInt64) -> Bool {
            guard let n = UserSpace.read(length, 4, { min(12, $0.native(0)) }) else { return false }
            return (n == 0 || UserSpace.write(address, n) {
                $0.native(0, 0x260c | (port << 32), Int(n))
            }) && UserSpace.write(length, 4) { $0.native(0, n) }
        }

        mutating func call(_ r: UserFrame) -> ResultCode {
            if r.x8 == 54 {
                if r.x1 == 0x4004_667f {
                    return UserSpace.write(r.x2, 4) { $0.native(0, UInt64(reply.count)) } ? .value(0) : .error(14)
                }
                return Interfaces.ioctl(r.x1, r.x2)
            }
            let option = (r.x1 & 0xffff_ffff, r.x2 & 0xffff_ffff)
            if r.x8 == 118 {
                let value: UInt64
                switch option {
                case (0xffff, 0x1002): value = UInt64(reply.bytes.count)
                case (0xffff, 0x1008): value = family == 38 ? 3 : 2
                case (0xffff, 0x1016): value = 0
                case (0xffff, 0x1019): value = family
                case (270, 11) where family == 38: value = extendedAck ? 1 : 0
                default: return .error(42)
                }
                guard let n = UserSpace.read(r.x4, 4, { min(4, $0.native(0)) }),
                      n == 0 || UserSpace.write(r.x3, n, { $0.native(0, value, Int(n)) }),
                      UserSpace.write(r.x4, 4, { $0.native(0, n) }) else { return .error(14) }
                return .value(0)
            }
            guard family == 38 else { return .error(45) } // unbound local ioctl socket
            switch r.x8 {
            case 32: return storeAddress(r.x1, r.x2, port: port) ? .value(0) : .error(14)
            case 105:
                guard option == (270, 11) else { return .error(42) } // NETLINK_EXT_ACK
                guard r.x4 & 0xffff_ffff == 4 else { return .error(22) }
                guard let on = UserSpace.read(r.x3, 4, { $0.native(0) }) else { return .error(14) }
                extendedAck = on != 0
                return .value(0)
            case 3, 4, 27, 28, 29, 121, 133:
                var io = NetworkIO()
                let input = r.x8 == 3 || r.x8 == 27 || r.x8 == 29
                if let error = io.load(r, receiving: input) { return .error(error) }
                return input ? receive(io) : send(io)
            default: return .error(45)
            }
        }
    }

    // Only the serialized syscall path mutates these descriptions. A
    // duplicated descriptor shares one reply until its final close.
    private typealias Table = InlineArray<8, Control>
    #if hasFeature(Embedded)
    private static func access<T>(_ body: (inout Table) -> T) -> T { unsafe body(&sockets) }
    nonisolated(unsafe) private static var sockets = Table(repeating: Control())
    #else
    private static func access<T>(_ body: (inout Table) -> T) -> T { body(&sockets) }
    private static var sockets = Table(repeating: Control())
    #endif

    static func open(family: UInt64, type: UInt64, protocolNumber: UInt64, uid: UInt64) -> ResultCode {
        guard family == 1 || family == 38 else { return .error(47) }
        guard type == (family == 1 ? 2 : 3), protocolNumber == 0 else { return .error(43) }
        return access { table in
            for i in 0..<table.count where table[i].family == 0 {
                table[i] = Control(family: family, port: UInt64(i + 1))
                return .value(UInt64(i))
            }
            return .error(55)
        }
    }

    static func close(_ index: Int) { access { $0[index] = Control() } }
    static func count(_ index: Int) -> UInt64 { access { UInt64($0[index].reply.count) } }
    static func poll(_ index: Int, _ events: UInt16) -> UInt16 {
        access { events & ($0[index].reply.count == 0 ? 4 : 0x41) }
    }
    static func call(_ r: UserFrame, index: Int, nonblocking: Bool) -> ResultCode {
        access { $0[index].call(r) }
    }
}
#endif
