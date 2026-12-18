#if RACCT
// FreeBSD 15.2 rctl(2), process subjects. Only install limits with a
// corresponding enforcement point. Unknown fields never widen a filter.
struct ResourceFilter {
    var error: UInt64?
    var pid: UInt64?
    var denyThreads = false
    var amount: UInt64?

    func matches(_ limit: UInt64) -> Bool { amount == nil || amount == limit }

    private static func number(_ token: Span<UInt8>) -> UInt64? {
        guard !token.isEmpty else { return nil }
        var result: UInt64 = 0
        for byte in token {
            guard byte >= 48 && byte <= 57 else { return nil }
            let digit = UInt64(byte - 48)
            guard result <= (UInt64(Int64.max) - digit) / 10 else { return nil }
            result = result * 10 + digit
        }
        return result
    }

    static func parse(_ bytes: Span<UInt8>) -> ResourceFilter {
        let invalid = ResourceFilter(error: 22)
        let unsupported = ResourceFilter(error: 45)
        var filter = ResourceFilter()
        var threads = false
        var field = 0, start = 0
        for i in 0...bytes.count {
            let c = i == bytes.count ? 0 : bytes[i]
            if c != 0 && c != 58 && c != 61 && c != 47 { continue }
            let token = bytes.extracting(start..<i)
            switch field {
            case 0:
                if token.equals("user") || token.equals("loginclass") || token.equals("jail") {
                    return unsupported
                }
                guard token.isEmpty || token.equals("process") else { return invalid }
            case 1:
                if !token.isEmpty {
                    guard start > 1, let pid = number(token) else { return invalid }
                    filter.pid = pid
                }
            case 2:
                threads = token.equals("nthr")
                if !token.isEmpty && !threads { return unsupported }
            case 3:
                if !token.isEmpty && !token.equals("deny") { return unsupported }
                filter.denyThreads = threads && token.equals("deny")
            case 4:
                guard let amount = number(token) else { return invalid }
                filter.amount = amount
            case 5:
                guard token.equals("process") else { return unsupported }
            default: return invalid
            }
            if c == 0 { break }
            guard (field < 3 && c == 58) || (field == 3 && c == 61) ||
                    (field == 4 && c == 47) else { return invalid }
            start = i + 1
            field += 1
        }
        return filter
    }
}

struct ResourceReply {
    // At most one deny rule per process, <= 64 processes. Refuse any
    // overflow instead of returning a truncated result.
    private var bytes = InlineArray<4096, UInt8>(repeating: 0)
    private var count = 0

    private mutating func put(_ byte: UInt8) {
        if count < bytes.count { bytes[count] = byte; count += 1 }
    }
    private mutating func text(_ s: String) {
        let value = s.utf8Span.span
        for byte in value { put(byte) }
    }
    private mutating func decimal(_ value: UInt64) {
        var n = value
        var digits = InlineArray<20, UInt8>(repeating: 0)
        var i = 0
        repeat {
            digits[i] = 48 + UInt8(n % 10)
            i += 1
            n /= 10
        } while n > 0
        while i > 0 { i -= 1; put(digits[i]) }
    }

    mutating func rule(_ pid: UInt64, _ limit: UInt64) {
        if count > 0 { put(44) }
        text("process:"); decimal(pid); text(":nthr:deny="); decimal(limit)
    }

    // Report only counters actually maintained by the scheduler and VM.
    mutating func usage(_ cpu: UInt64, _ wall: UInt64, memory: MemoryUsage, threads: Int) {
        text("cputime="); decimal(cpu)
        text(",datasize="); decimal(memory.data)
        text(",stacksize="); decimal(memory.stack)
        text(",memoryuse="); decimal(memory.resident)
        text(",maxproc=1,vmemoryuse="); decimal(memory.virtual)
        text(",nthr="); decimal(UInt64(threads))
        text(",wallclock="); decimal(wall)
    }

    func write(_ r: UserFrame) -> ResultCode {
        guard count < bytes.count, r.x3 > UInt64(count) else { return .error(34) }
        guard UserSpace.write(r.x2, UInt64(count + 1), { out in
            for i in 0...count { out[i] = bytes[i] }
        }) else { return .error(14) }
        return .value(0)
    }
}
#endif
