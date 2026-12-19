#if NETWORK
// IPv4 integers use network significance (10.0.2.15 == 0x0a00020f).
// Decode one complete, untagged Ethernet frame. No fragments or offload.
struct NetworkAddress: Equatable {
    var ip: UInt64 = 0
    var port: UInt64 = 0
    #if NATIVE_DISK && !XFCE
    // Boot sets these values on the sole CPU before starting userland.
    // Packet processing reads the configuration without borrowing Network.stack.
    private struct Interface {
        var guest: UInt64 = 0x0a00_020f
        var router: UInt64 = 0x0a00_0202
        var mask: UInt64 = 0xffff_ff00
        var dns: UInt64 = 0x0a00_0203
    }
    private nonisolated(unsafe) static var nic = Interface()
    static var guest: UInt64 { unsafe nic.guest }
    static var router: UInt64 { unsafe nic.router }
    static var mask: UInt64 { unsafe nic.mask }
    static var dns: UInt64 { unsafe nic.dns }

    // Build a bounded resolv.conf line from the four validated IPv4 octets.
    // The kernel owns this read-only file for the lifetime of the boot.
    static func resolver<T>(_ body: (Span<UInt8>) -> T) -> T {
        let prefix = "nameserver ".utf8Span.span
        var bytes = InlineArray<27, UInt8>(repeating: 0)
        for i in 0..<prefix.count { bytes[i] = prefix[i] }
        var i = prefix.count
        let address = dns
        for octet in 0..<4 {
            let value = UInt8(truncatingIfNeeded: address >> (24 - 8 * octet))
            if value >= 100 { bytes[i] = 48 + value / 100; i += 1 }
            if value >= 10 { bytes[i] = 48 + value / 10 % 10; i += 1 }
            bytes[i] = 48 + value % 10
            bytes[i + 1] = octet == 3 ? 10 : 46
            i += 2
        }
        return body(bytes.span.extracting(0..<i))
    }

    static func configure(guest: UInt64, router: UInt64, mask: UInt64, dns: UInt64) {
        unsafe nic = Interface(guest: guest, router: router, mask: mask, dns: dns)
    }
    #else
    static let guest: UInt64 = 0x0a00_020f
    static let router: UInt64 = 0x0a00_0202
    static let mask: UInt64 = 0xffff_ff00
    #endif
    static let loopback: UInt64 = 0x7f00_0001

    var local: Bool { ip == Self.guest || ip == Self.loopback }
    var unicast: Bool {
        ip >= 0x0100_0000 && ip < 0xe000_0000 && ip != (Self.guest | (Self.mask ^ 0xffff_ffff)) &&
            (ip >> 24 != 127 || ip == Self.loopback)
    }
    var hop: UInt64 { ip & Self.mask == Self.guest & Self.mask ? ip : Self.router }
}

struct NetworkFrame {
    var bytes = InlineArray<1514, UInt8>(repeating: 0)
    var count = 0
    static let transport = 34 // output: Ethernet + IPv4 without options

    func get(_ offset: Int, _ width: Int = 2) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<width { value = value << 8 | UInt64(bytes[offset + i]) }
        return value
    }

    mutating func put(_ offset: Int, _ value: UInt64, _ width: Int = 2) {
        for i in 0..<width { bytes[offset + width - i - 1] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }

    func checksum(_ start: Int, _ end: Int, pseudo: Bool = false) -> UInt64 {
        var sum: UInt64 = 0
        if pseudo {
            // IPv4 source, destination, protocol and transport length.
            sum = get(26) + get(28) + get(30) + get(32) + UInt64(bytes[23]) + UInt64(end - start)
        }
        // Accumulate high and low octets independently. No unaligned
        // word loads, and only one shift per transport checksum.
        var high: UInt64 = 0
        var low: UInt64 = 0
        var i = start
        while i + 1 < end {
            high += UInt64(bytes[i])
            low += UInt64(bytes[i + 1])
            i += 2
        }
        if i < end { high += UInt64(bytes[i]) }
        sum += (high << 8) + low
        while sum > 65535 { sum = (sum & 65535) + (sum >> 16) }
        return ~sum & 65535
    }

    mutating func ethernet(from: UInt64, to: UInt64, type: UInt64 = 0x0800) {
        put(0, to, 6)
        put(6, from, 6)
        put(12, type)
    }

    mutating func arp(_ mac: UInt64, to: UInt64, replyTo: UInt64 = 0) {
        count = 42
        ethernet(from: mac, to: replyTo == 0 ? 0xffff_ffff_ffff : replyTo, type: 0x0806)
        put(14, 1)
        put(16, 0x0800)
        put(18, 0x0604)
        put(20, replyTo == 0 ? 1 : 2)
        put(22, mac, 6)
        put(28, NetworkAddress.guest, 4)
        put(32, replyTo, 6)
        put(38, to, 4)
    }

    // The caller has staged the transport header and payload at byte 34.
    mutating func finish(from: UInt64, to: UInt64, proto: UInt8, ttl: UInt8 = 64) {
        put(14, 0x4500)
        put(16, UInt64(count - 14))
        put(18, 0)
        put(20, 0x4000) // DF, no fragmentation
        bytes[22] = ttl
        bytes[23] = proto
        put(24, 0)
        put(26, from, 4)
        put(30, to, 4)
        put(24, checksum(14, Self.transport))
        let field = Self.transport + (proto == 17 ? 6 : proto == 6 ? 16 : 2)
        put(field, 0)
        let value = checksum(Self.transport, count, pseudo: proto != 1)
        put(field, proto == 17 && value == 0 ? 65535 : value)
    }

    // Trim Ethernet padding. Check every length before using it as an offset.
    mutating func validateIPv4() -> Int? {
        guard count >= 34, count <= bytes.count, bytes[14] >> 4 == 4, bytes[22] != 0,
              get(20) & 0xbfff == 0 else { return nil }
        let start = 14 + Int(bytes[14] & 15) * 4
        let end = 14 + Int(get(16))
        guard start >= 34, end <= count, start + 8 <= end, checksum(14, start) == 0 else { return nil }
        switch bytes[23] {
        case 1: guard checksum(start, end) == 0 else { return nil }
        case 17:
            guard get(start + 4) == end - start,
                  get(start + 6) == 0 || checksum(start, end, pseudo: true) == 0 else { return nil }
        case 6:
            guard start + 20 <= end, bytes[start + 12] >> 4 >= 5,
                  start + Int(bytes[start + 12] >> 4) * 4 <= end,
                  checksum(start, end, pseudo: true) == 0 else { return nil }
        default: return nil
        }
        count = end
        return start
    }
}
#endif
