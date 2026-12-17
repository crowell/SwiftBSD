#if NETWORK
// FreeBSD's SCTP calls 472...474 have seven arguments. libc uses syscall(2)
// for all three. Process.trap normalizes the extra register or stack word.
extension UserFrame {
    fileprivate var sctpArgument: UInt64 {
        #if arch(x86_64)
        x15
        #else
        x6
        #endif
    }

    var sctpBlocking: Bool {
        if x8 == 474 {
            if sctpArgument == 0 { return true }
            return UserSpace.read(sctpArgument, 4, { $0[0] & 0x80 == 0 }) == true
        }
        return sctpArgument & 0x80 == 0
    }
}

// Local AF_INET / SOCK_SEQPACKET SCTP associations. Each endpoint can
// participate in multiple associations. The receive queue owns complete
// records, including the metadata needed after the sender closes. The
// ordering token lets peeloff move only the selected association's records
// without copying payloads or changing the other associations' order.
struct LocalSCTP {
    struct Side {
        var endpoint: Int
        var address: NetworkAddress
        var sequence = InlineArray<10, UInt16>(repeating: 0)
        var tsn: UInt32
    }

    struct Association {
        var id: UInt32
        var left: Side
        var right: Side

        func involves(_ index: Int) -> Bool { left.endpoint == index || right.endpoint == index }
        func peer(_ index: Int) -> Side { left.endpoint == index ? right : left }
    }

    struct Info {
        var stream: UInt16 = 0
        var sequence: UInt16 = 0
        var flags: UInt16 = 0
        var ppid: UInt32 = 0
        var tsn: UInt32 = 0
        var id: UInt32 = 0

        mutating func read(_ bytes: Span<UInt8>, modern: Bool) -> UInt64? {
            stream = UInt16(bytes.field(0, 2))
            flags = UInt16(bytes.field(modern ? 2 : 4, 2))
            ppid = UInt32(bytes.field(modern ? 4 : 8))
            id = UInt32(bytes.field(modern ? 12 : 28))
            if !modern && (bytes.field(16) != 0 || bytes.field(34, 2) != 0) { return 45 }
            return flags & ~0x400 == 0 ? nil : 45 // reliable ordered or SCTP_UNORDERED
        }

        func write(_ bytes: inout MutableSpan<UInt8>, at p: Int, modern: Bool) {
            bytes.field(p, UInt64(stream), 2)
            bytes.field(p + 2, UInt64(sequence), 2)
            bytes.field(p + 4, UInt64(flags), 2)
            bytes.field(p + 8, UInt64(ppid))
            bytes.field(p + (modern ? 12 : 20), UInt64(tsn))
            bytes.field(p + (modern ? 16 : 24), UInt64(tsn))
            bytes.field(p + (modern ? 24 : 28), UInt64(id))
        }
    }

    struct Message {
        var recipient = -1
        var order: UInt64 = 0
        var source = NetworkAddress()
        var info = Info()
        var size = 0
        var offset = 0
        var bytes = InlineArray<4096, UInt8>(repeating: 0)

        mutating func copyIn(_ io: borrowing NetworkIO) -> Bool {
            var n = 0
            for i in 0..<io.count {
                let vector = io.vectors.span[i]
                if vector.size == 0 { continue }
                guard UserSpace.read(vector.address, vector.size, { data -> Void in
                    for j in 0..<data.count { bytes[n + j] = data[j] }
                }) != nil else { return false }
                n += Int(vector.size)
            }
            offset = 0
            size = n
            return true
        }

        func copyOut(_ io: borrowing NetworkIO, length: Int) -> Bool {
            var n = 0
            for i in 0..<io.count where n < length {
                let vector = io.vectors.span[i]
                let count = min(length - n, Int(vector.size))
                if count == 0 { continue }
                guard UserSpace.write(vector.address, UInt64(count), { data in
                    for j in 0..<count { data[j] = bytes[offset + n + j] }
                }) else { return false }
                n += count
            }
            return true
        }
    }

    static var payloadSize: Int { 4096 }
    var associations = InlineArray<12, Association?>(repeating: nil)
    var messages = InlineArray<16, Message>(repeating: Message())
    var nextID: UInt32 = 3 // 0, 1, 2 are reserved association selectors
    var nextOrder: UInt64 = 1

    func first(_ index: Int) -> Int? {
        var result: Int?
        for i in 0..<messages.count where messages.span[i].recipient == index {
            if let result, messages.span[result].order < messages.span[i].order { continue }
            result = i
        }
        return result
    }

    func available(_ index: Int) -> Int {
        guard let i = first(index) else { return 0 }
        return messages.span[i].size - messages.span[i].offset
    }

    var free: Int? {
        for i in 0..<messages.count where messages.span[i].recipient < 0 { return i }
        return nil
    }

    func poll(_ index: Int, _ events: UInt16, eof: Bool) -> UInt16 {
        var result: UInt16 = eof ? events & 0x4000 : 0
        if eof || first(index) != nil { result |= events & 0x41 }
        if !eof && free != nil { result |= events & 4 }
        return result
    }

    // The peer lookup backs libc sctp_getassocid(3), including the
    // association returned by sctp_sendv. A local queue has no wire RTT
    // or retransmission timer. Report its record bound as the path MTU.
    func associationOption(_ r: UserFrame, at index: Int, peeled: Bool) -> ResultCode {
        guard let capacity = UserSpace.read(r.x4, 4, { $0.field(0) }) else { return .error(14) }
        let key = UInt32(truncatingIfNeeded: r.x2)
        let size: UInt64
        if key == 0x101 {
            guard capacity >= 152 else { return .error(22) }
            guard let requested = UserSpace.read(r.x3, 152, { $0.field(128) }) else { return .error(14) }
            var peer = NetworkAddress()
            if let reason = NetworkAddress.load(r.x3, length: 16, into: &peer) { return .error(reason) }
            var id: UInt32?
            for i in 0..<associations.count {
                if let link = associations.span[i], link.involves(index),
                   (requested == 0 || requested == link.id), link.peer(index).address == peer {
                    id = link.id
                    break
                }
            }
            guard let id else { return .error(2) }
            size = 152
            guard UserSpace.write(r.x3 + 128, 24, { bytes in
                bytes.update(repeating: 0)
                bytes.field(0, UInt64(id))
                bytes.field(4, 1) // SCTP_ACTIVE
                bytes.field(8, UInt64(Self.payloadSize * messages.count))
                bytes.field(20, UInt64(Self.payloadSize))
            }) else { return .error(14) }
        } else {
            guard !peeled else { return .error(22) }
            var count = 0
            for i in 0..<associations.count where associations.span[i]?.involves(index) == true {
                count += 1
            }
            size = key == 0x104 ? 4 : UInt64(4 + count * 4)
            guard capacity >= size else { return .error(22) }
            guard UserSpace.write(r.x3, size, { bytes in
                bytes.field(0, UInt64(count))
                if key == 0x105 {
                    var offset = 4
                    for i in 0..<associations.count {
                        if let link = associations.span[i], link.involves(index) {
                            bytes.field(offset, UInt64(link.id))
                            offset += 4
                        }
                    }
                }
            }) else { return .error(14) }
        }
        return UserSpace.write(r.x4, 4, { $0.field(0, size) }) ? .value(0) : .error(14)
    }

    mutating func receive(_ r: UserFrame, at index: Int, eof: Bool, events: Bool, modern: Bool) -> ResultCode {
        let generic = r.x8 == 474
        var frame = r
        if generic { frame.x8 = 120 } // iovec array
        var io = NetworkIO()
        if let error = io.load(frame, receiving: true) { return .error(error) }
        var flags = io.flags
        if generic && r.sctpArgument != 0 {
            guard let bits = UserSpace.read(r.sctpArgument, 4, { $0.field(0) }) else { return .error(14) }
            flags = bits
        }
        guard flags & ~0x82 == 0 else { return .error(45) }
        let from = generic ? r.x3 : io.name
        let fromLength = generic ? r.x4 : io.nameLength
        if generic && fromLength != 0 && UserSpace.read(fromLength, 4, { _ in true }) != true {
            return .error(14)
        }
        guard let i = first(index) else { return eof ? .value(0) : .error(35) }
        let remaining = messages[i].size - messages[i].offset
        let n = min(Int(io.size), remaining)
        guard messages[i].copyOut(io, length: n) else { return .error(14) }
        if from != 0 && (!generic || fromLength != 0),
           !messages[i].source.store(from, length: fromLength) { return .error(14) }
        let info = messages[i].info
        var resultFlags: UInt64 = n == remaining ? 8 : 0 // MSG_EOR
        if generic {
            if r.x5 != 0 && !UserSpace.write(r.x5, 128, { out in
                out.update(repeating: 0)
                info.write(&out, at: 0, modern: false)
            }) { return .error(14) }
            if r.sctpArgument != 0 && !UserSpace.write(r.sctpArgument, 4, { $0.field(0, resultFlags) }) {
                return .error(14)
            }
        } else if io.header != 0 {
            var count: UInt64 = 0
            if events || modern {
                let space: UInt64 = modern ? 48 : 144
                if io.control == 0 || io.controlLength < space {
                    resultFlags |= 0x20 // MSG_CTRUNC
                } else {
                    guard UserSpace.write(io.control, space, { bytes in
                        bytes.update(repeating: 0)
                        bytes.field(0, modern ? 44 : 144)
                        bytes.field(4, 132) // IPPROTO_SCTP
                        bytes.field(8, modern ? 5 : 2) // SCTP_RCVINFO or SCTP_SNDRCV
                        info.write(&bytes, at: 16, modern: modern)
                    }) else { return .error(14) }
                    count = space
                }
            }
            guard UserSpace.write(io.header + 40, 8, { bytes in
                bytes.field(0, count)
                bytes.field(4, resultFlags)
            }) else { return .error(14) }
        }
        if flags & 2 == 0 {
            if n == remaining { messages[i].recipient = -1 }
            else { messages[i].offset += n }
        }
        return .value(UInt64(n))
    }
}

extension NetworkStack {
    mutating func closeSCTP(_ index: Int) {
        for i in 0..<sctp.messages.count where sctp.messages.span[i].recipient == index {
            sctp.messages[i].recipient = -1
        }
        for i in 0..<sctp.associations.count {
            guard let link = sctp.associations.span[i], link.involves(index) else { continue }
            let peer = link.peer(index).endpoint
            if sockets[peer].sctpPeeled { sockets[peer].finReceived = true }
            sctp.associations[i] = nil
        }
        sockets[index] = NetworkSocket()
    }

    private mutating func peel(_ index: Int, id: UInt32) -> ResultCode {
        guard !sockets[index].sctpPeeled else { return .error(45) }
        for i in 0..<sctp.associations.count {
            guard var link = sctp.associations.span[i], link.id == id, link.involves(index) else { continue }
            let result = open(type: 5, protocolNumber: 132, uid: sockets[index].owner)
            guard case .value(let slot) = result else { return result }
            let child = Int(slot)
            sockets[child].sctpPeeled = true
            sockets[child].sctpEvents = sockets[index].sctpEvents
            sockets[child].sctpNoDelay = sockets[index].sctpNoDelay
            sockets[child].sctpReceiveInfo = sockets[index].sctpReceiveInfo
            sockets[child].peer = link.peer(index).address
            if link.left.endpoint == index {
                sockets[child].local = link.left.address
                link.left.endpoint = child
            } else {
                sockets[child].local = link.right.address
                link.right.endpoint = child
            }
            sctp.associations[i] = link
            for k in 0..<sctp.messages.count where sctp.messages.span[k].recipient == index &&
                sctp.messages.span[k].info.id == id {
                sctp.messages[k].recipient = child
            }
            return result
        }
        return .error(2)
    }

    // Resolve by association id first. The listener can disappear after
    // peeloff, so an established peer address must still find its link.
    private mutating func route(_ index: Int, to target: NetworkAddress?, id: UInt32) -> ResultCode {
        guard MACInterface.allows(loop: true) else { return .error(1) }
        if let target, target.ip != NetworkAddress.loopback { return .error(45) }
        var free: Int?
        for i in 0..<sctp.associations.count {
            guard let link = sctp.associations.span[i] else { free = i; continue }
            if !link.involves(index) || (id != 0 && link.id != id) { continue }
            if let target {
                if link.peer(index).address != target { continue }
            } else if id == 0 && !sockets[index].sctpPeeled { continue }
            return .value(UInt64(i))
        }
        if sockets[index].sctpPeeled { return .error(57) }
        guard id == 0, let target, target.port != 0 else { return .error(2) }
        guard let free, sctp.nextID != .max else { return .error(55) }
        var server: Int?
        for i in 0..<sockets.count where i != index && sockets[i].proto == 132 &&
            sockets[i].backlog > 0 && sockets[i].local.port == target.port {
            if sockets[i].local.ip == 0 || sockets[i].local.ip == target.ip { server = i; break }
        }
        guard let server else { return .error(61) }
        if sockets[index].local.port == 0,
           let error = bind(index, NetworkAddress(ip: NetworkAddress.loopback)) { return .error(error) }
        let source = NetworkAddress(ip: NetworkAddress.loopback, port: sockets[index].local.port)
        let random = cpu_random()
        let left = LocalSCTP.Side(endpoint: index, address: source, tsn: UInt32(truncatingIfNeeded: random))
        let right = LocalSCTP.Side(endpoint: server, address: target, tsn: UInt32(random >> 32))
        sctp.associations[free] = LocalSCTP.Association(id: sctp.nextID, left: left, right: right)
        sctp.nextID += 1
        return .value(UInt64(free))
    }

    private mutating func sendSCTP(_ r: UserFrame, at index: Int) -> ResultCode {
        let generic = r.x8 == 472 || r.x8 == 473
        if generic && r.sctpArgument == .max { return .error(14) }
        var frame = r
        if generic {
            frame.x8 = r.x8 == 472 ? 4 : 121
            frame.x2 &= 0xffff_ffff
        }
        var io = NetworkIO()
        if let error = io.load(frame, receiving: false, local: true) { return .error(error) }
        let flags = generic ? r.sctpArgument & 0xffff_ffff : io.flags
        guard flags & ~0x20080 == 0 else { return .error(45) }
        var info = LocalSCTP.Info()
        if generic && r.x5 != 0 {
            guard let error = UserSpace.read(r.x5, 128, { info.read($0, modern: false) }) else { return .error(14) }
            if let error { return .error(error) }
        }
        if io.controlLength > 0 {
            guard io.controlLength == 32 || io.controlLength == 144 else { return .error(22) }
            guard let error = UserSpace.read(io.control, io.controlLength, { bytes -> UInt64? in
                let modern = bytes.count == 32
                guard bytes.field(0) == io.controlLength, bytes.field(4) == 132,
                      bytes.field(8) == (modern ? 4 : 2) else { return 22 }
                return info.read(bytes.extracting(16..<bytes.count), modern: modern)
            }) else { return .error(14) }
            if let error { return .error(error) }
        }
        guard info.stream < 10 else { return .error(22) }
        var target: NetworkAddress?
        let name = generic ? r.x3 : io.name
        let length = generic ? r.x4 & 0xffff_ffff : io.nameLength
        if length != 0 {
            var address = NetworkAddress()
            if let error = NetworkAddress.load(name, length: length, into: &address) { return .error(error) }
            target = address
        }
        guard io.size > 0 else { return .error(22) }
        guard io.size <= LocalSCTP.payloadSize else { return .error(40) }
        guard let slot = sctp.free else { return .error(35) }
        guard sctp.messages[slot].copyIn(io) else { return .error(14) }
        let routed = route(index, to: target, id: info.id)
        guard case .value(let selected) = routed else { return routed }
        let i = Int(selected)
        guard var link = sctp.associations.span[i] else { return .error(57) }
        let left = link.left.endpoint == index
        var side = left ? link.left : link.right
        info.id = link.id
        info.tsn = side.tsn
        side.tsn &+= 1
        if info.flags & 0x400 == 0 {
            info.sequence = side.sequence[Int(info.stream)]
            side.sequence[Int(info.stream)] &+= 1
        }
        if left { link.left = side } else { link.right = side }
        sctp.associations[i] = link
        sctp.messages[slot].source = side.address
        sctp.messages[slot].recipient = link.peer(index).endpoint
        sctp.messages[slot].info = info
        sctp.messages[slot].order = sctp.nextOrder
        sctp.nextOrder &+= 1
        return .value(io.size)
    }

    mutating func callSCTP(_ r: UserFrame, index: Int) -> ResultCode {
        switch r.x8 {
        case 471: return peel(index, id: UInt32(truncatingIfNeeded: r.x1))
        case 472, 473, 4, 28, 121, 133: return sendSCTP(r, at: index)
        case 474, 3, 27, 29, 120:
            return sctp.receive(r, at: index, eof: sockets[index].finReceived,
                                events: sockets[index].sctpEvents, modern: sockets[index].sctpReceiveInfo)
        case 104, 98:
            var address = NetworkAddress()
            if let error = NetworkAddress.load(r.x1, length: r.x2, into: &address) { return .error(error) }
            if r.x8 == 98 {
                let result = route(index, to: address, id: 0)
                if case .error = result { return result }
                return .value(0)
            }
            guard address.ip == 0 || address.ip == NetworkAddress.loopback else { return .error(49) }
            if let error = bind(index, address) { return .error(error) }
            return .value(0)
        case 106:
            guard !sockets[index].sctpPeeled else { return .error(45) }
            if sockets[index].local.port == 0, let error = bind(index, NetworkAddress()) { return .error(error) }
            sockets[index].backlog = Int(max(0, Int32(truncatingIfNeeded: r.x1)))
            return .value(0)
        case 31, 32:
            if r.x8 == 31 && !sockets[index].sctpPeeled { return .error(57) }
            let address = r.x8 == 31 ? sockets[index].peer : sockets[index].local
            return address.store(r.x1, length: r.x2) ? .value(0) : .error(14)
        case 105, 118:
            if UInt32(truncatingIfNeeded: r.x1) != 132 { return sockets[index].option(r) }
            let key = UInt32(truncatingIfNeeded: r.x2)
            if r.x8 == 118 && (key == 0x101 || key == 0x104 || key == 0x105) {
                return sctp.associationOption(r, at: index, peeled: sockets[index].sctpPeeled)
            }
            return sockets[index].sctpOption(r)
        default: return .error(45)
        }
    }
}

private extension NetworkSocket {
    mutating func sctpOption(_ r: UserFrame) -> ResultCode {
        let key = UInt32(truncatingIfNeeded: r.x2)
        guard key == 4 || key == 12 || key == 31 else { return .error(42) }
        let length: UInt64 = key == 12 ? 11 : 4
        if r.x8 == 105 {
            guard r.x4 & 0xffff_ffff == length else { return .error(22) }
            guard let value = UserSpace.read(r.x3, length, { data -> UInt64 in
                if key == 12 {
                    for i in 1..<data.count where data[i] != 0 { return 2 }
                    return data[0] == 0 ? 0 : 1
                }
                return data.field(0) == 0 ? 0 : 1
            }) else { return .error(14) }
            guard value != 2 else { return .error(45) }
            if key == 12 { sctpEvents = value != 0 }
            if key == 31 { sctpReceiveInfo = value != 0 }
            if key == 4 { sctpNoDelay = value != 0 }
            return .value(0)
        }
        let enabled = key == 12 ? sctpEvents : key == 31 ? sctpReceiveInfo : sctpNoDelay
        guard let capacity = UserSpace.read(r.x4, 4, { $0.field(0) }) else { return .error(14) }
        let n = min(length, capacity)
        guard UserSpace.write(r.x3, n, { bytes in
            bytes.update(repeating: 0)
            if n > 0 { bytes[0] = enabled ? 1 : 0 }
        }), UserSpace.write(r.x4, 4, { $0.field(0, n) }) else { return .error(14) }
        return .value(0)
    }
}
#endif
