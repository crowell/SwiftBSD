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
        var kind: UInt64 { loop ? 24 : 6 } // IFT_LOOP or IFT_ETHER
        func withName(_ body: (String) -> Void) {
            if loop { body("lo0"); return }
            #if arch(x86_64) && NATIVE_DISK && VIRTIO && !XFCE
            if Network.usingE1000 { body("em0"); return }
            #endif
            body("vtnet0")
        }

        init?(_ index: UInt64) {
            self.index = index
            // Loopback belongs to the stack and survives an absent Ethernet NIC.
            if index == 1 {
                ip = UInt32(NetworkAddress.loopback)
                mac = 0
            } else {
                guard index == 2, let address = Network.interfaceIPv4 else { return nil }
                ip = address
                mac = Network.interfaceMAC
            }
        }

        static func index(_ bytes: Span<UInt8>) -> UInt64? {
            var end = 0
            while end < bytes.count && bytes[end] != 0 { end += 1 }
            guard end > 0, end < 16, end < bytes.count else { return nil }
            let name = bytes.extracting(0..<end)
            if name.equals("lo0") { return 1 }
            #if arch(x86_64) && NATIVE_DISK && VIRTIO && !XFCE
            if Network.usingE1000 { return name.equals("em0") ? 2 : nil }
            #endif
            if name.equals("vtnet0") { return 2 }
            return nil
        }
    }

    // These prefixes describe NetworkAddress.local and .hop. The stack
    // short-circuits local traffic and has a single fixed Ethernet gateway.
    private struct Route {
        let destination: UInt32
        let mask: UInt32
        let gateway: UInt32
        let index: UInt64
        var length: Int { mask.nonzeroBitCount }

        init(_ number: Int, _ nic: Link) {
            index = number < 2 ? 1 : nic.index
            gateway = number == 3 ? UInt32(NetworkAddress.router) : 0
            mask = number < 2 ? .max : (number == 2 ? nic.mask : 0)
            destination = (number == 0 ? UInt32(NetworkAddress.loopback) : nic.ip) & mask
        }
    }

    // libc getifaddrs(3) reads CTL_NET.PF_ROUTE.0.af.NET_RT_IFLISTL.index.
    // Each RTM_IFINFO is immediately followed by its RTM_NEWADDR. The LP64
    // structures are defined in sys/net/if.h and sys/net/if_dl.h.
    static func sysctl(_ r: UserFrame) -> ResultCode? {
        guard r.x8 == 202, r.x1 & 0xffff_ffff == 6 else { return nil }
        guard let (prefix, proto, family, op, index) = UserSpace.read(r.x0, 24, {
            ($0.native(0, 8), $0.native(8), $0.native(12), $0.native(16), $0.native(20))
        }) else { return .error(14) }
        guard prefix == 0x11_0000_0004, proto == 0, op == 3 || op == 5 else { return nil }
        guard r.x4 == 0 else { return .error(1) }
        guard family < 47 else { return .error(22) } // AF_MAX
        var result = InlineArray<896, UInt8>(repeating: 0)
        var count = 0
        for id: UInt64 in 1...2 where index == 0 || index == id {
            guard let link = Link(id) else { continue }
            var bytes = result.mutableSpan
            count += encodeInfo(link, long: op == 5, addresses: family == 0 || family == 2,
                                into: &bytes, start: count)
        }
        var n = UInt64(count)
        if r.x2 != 0 {
            guard let space = UserSpace.read(r.x3, 8, { $0.native(0, 8) }) else { return .error(14) }
            n = min(n, space)
            if n != 0 && !UserSpace.write(r.x2, n, { bytes in
                for i in 0..<bytes.count { bytes[i] = result[i] }
            }) { return .error(14) }
        }
        if r.x3 != 0 && !UserSpace.write(r.x3, 8, { $0.native(0, n, 8) }) { return .error(14) }
        return n == count ? .value(0) : .error(12)
    }

    private static func encodeInfo(_ link: Link, long: Bool, addresses: Bool,
                                   into bytes: inout MutableSpan<UInt8>, start: Int) -> Int {
        let data = start + (long ? 24 : 16)
        let sdl = data + 152 // sizeof(struct if_data)
        let next = sdl + 56 // sockaddr_dl, rounded to an 8-byte boundary
        bytes.native(start, UInt64(next - start) | 0x0e05_0000)
        bytes.native(start + 4, 0x10) // RTA_IFP
        bytes.native(start + 8, link.flags)
        bytes.native(start + 12, link.index, 2)
        if long { bytes.native(start + 16, 176 | 24 << 16) } // header length, if_data offset
        bytes.native(data, link.kind, 1)
        bytes[data + 2] = link.loop ? 0 : 6
        bytes[data + 3] = link.loop ? 0 : 14
        bytes[data + 4] = 2 // LINK_STATE_UP
        bytes.native(data + 6, 152, 2)
        bytes.native(data + 8, link.mtu)
        bytes.native(sdl, 54 | 18 << 8 | link.index << 16) // AF_LINK
        bytes.native(sdl + 4, link.kind, 1)
        bytes[sdl + 6] = link.loop ? 0 : 6
        link.withName { text in
            let name = text.utf8Span.span
            bytes[sdl + 5] = UInt8(name.count)
            for i in 0..<name.count { bytes[sdl + 8 + i] = name[i] }
            if !link.loop { bytes.native(sdl + 8 + name.count, link.mac.byteSwapped >> 16, 6) }
        }
        guard addresses else { return next - start }

        let addr = next + (long ? 176 : 20)
        let end = (addr + (link.loop ? 32 : 48) + 7) & ~7
        bytes.native(next, UInt64(end - next) | 0x0c05_0000)
        bytes.native(next + 4, link.loop ? 0x24 : 0xa4) // NETMASK, IFA, optional BRD
        bytes.native(next + 12, link.index, 2)
        if long {
            bytes.native(next + 16, 176 | 24 << 16)
            bytes.native(next + 30, 152, 2)
        }
        for i in 0..<(link.loop ? 2 : 3) {
            let ip = i == 0 ? link.mask : (i == 1 ? link.ip : link.broadcast)
            bytes.native(addr + 16 * i, 0x0210) // sockaddr_in
            bytes.native(addr + 16 * i + 4, UInt64(ip.byteSwapped))
        }
        return end - start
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
                link.withName { name($0) }
                attribute(8, 0, 4) // IFA_FLAGS
            } else {
                append(0, 2)
                append(link.kind, 2)
                append(link.index)
                append(link.flags | 0x0100_0000) // IFF_LOWER_UP
                append(0)
                link.withName { name($0) }
                attribute(4, link.mtu, 4)
                attribute(16, 6, 1) // IFLA_OPERSTATE, IF_OPER_UP
                if !link.loop {
                    attribute(1, link.mac.byteSwapped >> 16, 6)
                    attribute(2, 0xffff_ffff_ffff, 6)
                }
            }
        }

        mutating func routeError(_ request: Span<UInt8>, port: UInt64, code: UInt64) {
            header(2, request.native(8), port, multi: false) // NLMSG_ERROR
            set(0, 36)
            set(6, 0x100, 2) // NLM_F_CAPPED, only the original header follows
            append(code) // native FreeBSD errno is positive
            for i in 0..<16 { append(UInt64(request[i]), 1) }
        }

        mutating func route(_ request: Span<UInt8>, port: UInt64, adding: Bool, dump: Bool) -> UInt64? {
            guard request.count >= 28, request[17] <= 32 else { return 22 }
            let flags = request.native(6, 2)
            guard request[16] == 2 || (dump && request[16] == 0),
                  request.native(18, 3) == 0, request[23] <= 1,
                  request.native(24) & ~0x800 == 0,
                  adding ? (flags & ~0xc05 == 0 && flags & 0x400 != 0) : flags & ~0x305 == 0
            else { return 45 }
            var dst: UInt32?
            var gateway: UInt32 = 0
            var index: UInt64 = 0
            var seen: UInt64 = 0
            var pos = 28
            while pos < request.count {
                guard request.count - pos >= 8, request.native(pos, 2) == 8 else { return 22 }
                let type = request.native(pos + 2, 2)
                let value = request.native(pos + 4)
                guard type <= 15 else { return 45 }
                guard seen & (1 << type) == 0 else { return 22 }
                seen |= 1 << type
                switch type {
                case 1: dst = UInt32(value).byteSwapped
                case 4: index = value
                case 5 where adding: gateway = UInt32(value).byteSwapped
                case 14: if value & ~0x807 != 0 { return 45 } // UP, GATEWAY, HOST, STATIC
                case 15: if value != 0 { return 22 } // FIB 0
                default: return 45
                }
                pos += 8
            }
            guard dump ? (dst == nil && !adding) : dst != nil else { return 22 }
            let ip = dst ?? 0
            let exact = adding || request.native(24) & 0x800 != 0 || request[17] != 32
            let address = NetworkAddress(ip: UInt64(ip))
            let sequence = request.native(8)
            if let nic = Link(2) ?? Link(1) {
                // Longest prefixes first. Policy rejects non-unicast
                // addresses even when a default route exists.
                for number in 0..<(nic.loop ? 1 : 4) {
                    let item = Route(number, nic)
                    if !dump {
                        if exact {
                            guard item.destination == ip && item.length == request[17] else { continue }
                        } else {
                            guard address.unicast, (item.index == 1) == address.local,
                                  ip & item.mask == item.destination else { continue }
                            if !address.local && address.hop != (item.gateway == 0 ? ip : item.gateway) {
                                continue
                            }
                        }
                    }
                    if index != 0 && item.index != index { continue }
                    if adding {
                        routeError(request, port: port, code: item.gateway == gateway ? 17 : 45)
                        return nil
                    }
                    let start = count
                    header(24, sequence, port, multi: dump) // RTM_NEWROUTE
                    append(2 | UInt64(item.length) << 8) // AF_INET and prefix
                    let local = item.index == 1
                    let scope: UInt64 = local ? 254 : (item.gateway == 0 ? 253 : 0)
                    append(0x0100_0200 | scope << 16) // RTPROT_KERNEL, RTN_UNICAST
                    append(0)
                    attribute(1, UInt64(item.destination.byteSwapped), 4)
                    attribute(4, item.index, 4)
                    if item.gateway != 0 { attribute(5, UInt64(item.gateway.byteSwapped), 4) }
                    attribute(14, 0x100001 | (local ? 0x200004 : (item.gateway == 0 ? 0 : 2)), 4)
                    attribute(15, 0, 4)
                    set(start, UInt64(count - start))
                    if !dump { return nil }
                }
            }
            if dump { done(sequence, port) }
            else { routeError(request, port: port, code: adding ? 45 : 3) }
            return nil
        }

        mutating func done(_ sequence: UInt64, _ port: UInt64) {
            let start = count
            header(3, sequence, port, multi: true) // NLMSG_DONE
            append(0)
            set(start, 20)
        }

        mutating func answer(_ request: Span<UInt8>, port: UInt64) -> UInt64? {
            guard request.count >= 16, request.native(0) == request.count else { return 22 }
            let type = request.native(4, 2)
            let flags = request.native(6, 2)
            let sequence = request.native(8)
            let dump = flags & 0x300 == 0x300
            guard flags & 1 != 0 else { return 45 }
            if type == 24 || type == 26 {
                return route(request, port: port, adding: type == 24, dump: dump)
            }
            guard flags & ~0x305 == 0, type == 18 || type == 22 else { return 45 }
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
            if dump { done(sequence, port) }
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
