#if NETWORK
// FreeBSD LP64 uses little-endian socklen_t/int fields but big-endian
// addresses and ports. Decode explicitly instead of aliasing user structs.
extension Span where Element == UInt8 {
    func field(_ offset: Int, _ n: Int = 4) -> UInt64 {
        var result: UInt64 = 0
        for i in 0..<n { result |= UInt64(self[offset + i]) << (i * 8) }
        return result
    }
}

extension MutableSpan where Element == UInt8 {
    mutating func field(_ offset: Int, _ value: UInt64, _ n: Int = 4) {
        for i in 0..<n { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

extension NetworkAddress {
    // The IPv6 namespace is loopback only. Keep :: and ::1 distinct,
    // and never send an IPv6 destination to the IPv4 wire driver.
    static func load(_ address: UInt64, length: UInt64, into result: inout NetworkAddress,
                     ipv6: Bool = false) -> UInt64? {
        if ipv6 {
            guard length & 0xffff_ffff == 28 else { return 22 }
            guard let code = UserSpace.read(address, 28, { bytes -> UInt64 in
                guard bytes[1] == 28 else { return 47 }
                guard bytes.field(8, 8) == 0, bytes.field(16, 7) == 0,
                      bytes[23] <= 1, bytes.field(24) == 0 else { return 51 }
                result = NetworkAddress(ip: bytes[23] == 1 ? loopback : 0,
                                        port: UInt64(UInt16(bytes.field(2, 2)).byteSwapped))
                return 0
            }) else { return 14 }
            return code == 0 ? nil : code
        }
        guard length & 0xffff_ffff == 16 else { return 22 }
        guard let portAndIP = UserSpace.read(address, 16, { bytes -> NetworkAddress? in
            guard bytes[1] == 2 else { return nil }
            return NetworkAddress(ip: UInt64(UInt32(bytes.field(4)).byteSwapped),
                                  port: UInt64(UInt16(bytes.field(2, 2)).byteSwapped))
        }) else { return 14 }
        guard let portAndIP else { return 47 }
        result = portAndIP
        return nil
    }

    func store(_ address: UInt64, length: UInt64, fullLength: Bool = false, ipv6: Bool = false) -> Bool {
        guard let size = UserSpace.read(length, 4, { $0.field(0) }) else { return false }
        let capacity: UInt64 = ipv6 ? 28 : 16
        let n = min(capacity, size)
        let copied = n == 0 || UserSpace.write(address, n) { bytes in
            if ipv6 {
                let bits = UInt64(0x1c1c) | (UInt64(UInt16(port).byteSwapped) << 16)
                bytes.field(0, bits, min(4, bytes.count))
                if bytes.count > 4 {
                    for i in 4..<bytes.count { bytes[i] = i == 23 && ip == Self.loopback ? 1 : 0 }
                }
                return
            }
            let bits = UInt64(0x0210) | (UInt64(UInt16(port).byteSwapped) << 16)
                | (UInt64(UInt32(ip).byteSwapped) << 32)
            bytes.field(0, bits, bytes.count)
        }
        return copied && UserSpace.write(length, 4) { $0.field(0, fullLength ? capacity : n) }
    }
}

// Snapshot all iovecs before writing output so aliased output buffers cannot
// change later pointers. No address is kept across a blocking syscall retry.
struct NetworkIO {
    struct Vector {
        var address: UInt64 = 0
        var size: UInt64 = 0
    }

    // Keep short transfers inline. The BSP delivers one syscall at a time
    // after joining user CPUs, and no I/O snapshot survives a retry. Reuse
    // the overflow area so UIO_MAXIOV doesn't cost 16 KiB per stack copy.
    struct Vectors {
        private var first = InlineArray<16, Vector>(repeating: Vector())
        nonisolated(unsafe) private static var extra = InlineArray<1008, Vector>(repeating: Vector())
        var count: Int { 1024 }

        subscript(_ i: Int) -> Vector {
            get {
                if i < first.count { return first[i] }
                return unsafe Self.extra[i - first.count]
            }
            set {
                if i < first.count { first[i] = newValue }
                else { unsafe Self.extra[i - first.count] = newValue }
            }
        }
    }
    private(set) var vectors = Vectors()
    private(set) var count = 0
    private(set) var size: UInt64 = 0
    private(set) var flags: UInt64 = 0
    private(set) var name: UInt64 = 0
    private(set) var nameLength: UInt64 = 0
    private(set) var header: UInt64 = 0
    private(set) var control: UInt64 = 0
    private(set) var controlLength: UInt64 = 0

    mutating func load(_ r: UserFrame, receiving: Bool, local: Bool = false) -> UInt64? {
        var pointer = r.x1
        var entries = r.x2 & 0xffff_ffff
        if r.x8 == 27 || r.x8 == 28 { // recvmsg, sendmsg
            header = r.x1
            flags = r.x2 & 0xffff_ffff
            guard UserSpace.read(header, 48, { bytes -> Void in
                name = bytes.field(0, 8)
                nameLength = receiving ? header + 8 : bytes.field(8)
                pointer = bytes.field(16, 8)
                entries = bytes.field(24)
                control = bytes.field(32, 8)
                controlLength = bytes.field(40)
            }) != nil else { return 14 }
            // AF_LOCAL validates and snapshots control in Filesystem.
            if !receiving && controlLength > 0 && !local { return 45 }
        } else if r.x8 != 121 && r.x8 != 120 { // read, write, recvfrom, sendto
            if r.x8 == 29 || r.x8 == 133 {
                flags = r.x3 & 0xffff_ffff
                name = r.x4
                nameLength = r.x5
            }
            count = 1
            size = r.x2
            vectors[0] = Vector(address: pointer, size: size)
            return size > Int.max ? 22 : nil
        }
        guard entries <= vectors.count else { return r.x8 == 120 || r.x8 == 121 ? 22 : 40 }
        count = Int(entries)
        if count == 0 { return nil }
        guard UserSpace.read(pointer, entries * 16, { bytes -> Void in
            for i in 0..<count {
                vectors[i] = Vector(address: bytes.field(i * 16, 8), size: bytes.field(i * 16 + 8, 8))
            }
        }) != nil else { return 14 }
        for i in 0..<count {
            guard vectors[i].size <= UInt64(Int.max) - size else { return 22 }
            size += vectors[i].size
        }
        return nil
    }

    func copyIn(_ packet: inout NetworkFrame, at start: Int) -> Bool {
        var offset = start
        for i in 0..<count {
            let n = min(vectors[i].size, UInt64(packet.count - offset))
            if n == 0 { continue }
            guard UserSpace.read(vectors[i].address, n, { bytes -> Void in
                for j in 0..<bytes.count { packet.bytes[offset + j] = bytes[j] }
            }) != nil else { return false }
            offset += Int(n)
        }
        return true
    }

    func copyOut(_ socket: inout NetworkSocket, length: Int) -> Bool {
        var offset = 0
        for i in 0..<count {
            let n = min(vectors[i].size, UInt64(length - offset))
            if n == 0 { continue }
            guard UserSpace.write(vectors[i].address, n, { bytes in
                socket.readBytes(&bytes, offset: offset)
            }) else { return false }
            offset += Int(n)
        }
        let message = socket.messages[socket.first]
        let source = socket.proto == 6 ? socket.peer : message.source
        if name != 0 && !source.store(name, length: nameLength, ipv6: socket.ipv6) { return false }
        guard header != 0 else { return true }

        var resultFlags: UInt64 = socket.proto != 6 && length < message.size ? 0x10 : 0 // MSG_TRUNC
        var ancillary: UInt64 = 0
        if socket.timestamp && socket.proto != 6 && control != 0 {
            if controlLength >= 32 {
                let stamp = socket.monotonic
                    ? (message.timestamp / 1_000_000_000, message.timestamp % 1_000_000_000)
                    : message.arrived
                guard let stamp, UserSpace.write(control, 32, { bytes in
                    bytes.field(0, 32)
                    bytes.field(4, 0xffff) // SOL_SOCKET
                    bytes.field(8, socket.monotonic ? 6 : 2, 8) // SCM_MONOTONIC or SCM_TIMESTAMP, zero pad
                    bytes.field(16, stamp.0, 8)
                    bytes.field(24, socket.monotonic ? stamp.1 : stamp.1 / 1000, 8)
                }) else { return false }
                ancillary = 32
            } else { resultFlags |= 0x20 } // MSG_CTRUNC
        }
        return UserSpace.write(header + 40, 8) { bytes in
            bytes.field(0, ancillary)
            bytes.field(4, resultFlags)
        }
    }
}

extension NetworkSocket {
    mutating func option(_ r: UserFrame) -> ResultCode {
        let level = r.x1 & 0xffff_ffff
        let name = r.x2 & 0xffff_ffff
        if r.x8 == 105 { // setsockopt
            guard r.x4 & 0xffff_ffff == 4 else { return .error(22) }
            guard let value = UserSpace.read(r.x3, 4, { $0.field(0) }) else { return .error(14) }
            switch (level, name) {
            case (41, 27) where ipv6: // IPV6_V6ONLY
                guard local.port == 0 else { return .error(22) }
                guard value != 0 else { return .error(42) } // no IPv4-mapped sockets
            case (0, 19) where !ipv6, (41, 14) where ipv6: // IP_PORTRANGE, IPV6_PORTRANGE
                guard value <= 2 else { return .error(22) }
                portRange = value
            case (0, 4):
                guard value > 0 && value <= 255 else { return .error(22) }
                ttl = UInt8(value)
            case (6, 1) where proto == 6: options.noDelay = value != 0
            case (6, 4) where proto == 6:
                options.noPush = value != 0
                if !options.noPush { flushTCP() }
            case (6, 256) where proto == 6: // TCP_KEEPIDLE, seconds
                guard value <= UInt32.max / 1000 else { return .error(22) }
                options.idle = value == 0 ? 7200 : value
                keepAt = 0
            case (6, 512) where proto == 6: // TCP_KEEPINTVL
                guard value <= UInt32.max / 1000 else { return .error(22) }
                options.interval = value == 0 ? 75 : value
            case (6, 1024) where proto == 6: options.count = value == 0 ? 8 : value
            case (0xffff, 8) where proto == 6: options.keepAlive = value != 0
            case (0xffff, 0x200) where proto != 1: reusePort = value != 0
            case (0xffff, 0x400) where proto != 6: timestamp = value != 0
            case (0xffff, 0x800): noSignal = value != 0 // SO_NOSIGPIPE
            case (0xffff, 0x1017) where proto != 6:
                guard value == 3 || value == 0 else { return .error(22) }
                monotonic = value == 3
            default: return .error(42)
            }
            return .value(0)
        }
        let value: UInt64
        switch (level, name) {
        case (41, 27) where ipv6: value = 1
        case (0, 19) where !ipv6, (41, 14) where ipv6: value = portRange
        case (0, 4): value = UInt64(ttl)
        case (6, 1) where proto == 6: value = options.noDelay ? 4 : 0 // TF_NODELAY
        case (6, 4) where proto == 6: value = options.noPush ? 0x1000 : 0 // TF_NOPUSH
        case (6, 256) where proto == 6: value = options.idle
        case (6, 512) where proto == 6: value = options.interval
        case (6, 1024) where proto == 6: value = options.count
        case (0xffff, 8) where proto == 6: value = options.keepAlive ? 8 : 0
        case (0xffff, 0x200) where proto != 1: value = reusePort ? 1 : 0
        case (0xffff, 2): value = tcp == .listening ? 1 : 0 // SO_ACCEPTCONN
        case (0xffff, 0x1011) where tcp == .listening: value = UInt64(backlog)
        case (0xffff, 0x1012) where tcp == .listening: value = UInt64(pendingCount)
        case (0xffff, 0x1013) where tcp == .listening: value = 0
        case (0xffff, 0x400): value = timestamp ? 1 : 0
        case (0xffff, 0x800): value = noSignal ? 0x800 : 0
        case (0xffff, 0x1001) where tcp == .loopback: value = UInt64(bytes.count)
        case (0xffff, 0x1001): value = proto == 6 ? 2920 : proto == 17 ? 9216 : 1480
        case (0xffff, 0x1002): value = UInt64(bytes.count)
        case (0xffff, 0x1007): value = error
        case (0xffff, 0x1008) where proto == 132: value = sctpPeeled ? 1 : 5
        case (0xffff, 0x1008): value = proto == 6 ? 1 : proto == 17 ? 2 : 3
        case (0xffff, 0x1016): value = UInt64(proto)
        case (0xffff, 0x1017): value = monotonic ? 3 : 0
        case (0xffff, 0x1019): value = ipv6 ? 28 : 2
        default: return .error(42)
        }
        guard let size = UserSpace.read(r.x4, 4, { $0.field(0) }) else { return .error(14) }
        let n = min(size, 4)
        guard UserSpace.write(r.x3, n, { $0.field(0, value, Int(n)) }),
              UserSpace.write(r.x4, 4, { $0.field(0, n) }) else { return .error(14) }
        if name == 0x1007 { error = 0 }
        return .value(0)
    }
}
#endif
