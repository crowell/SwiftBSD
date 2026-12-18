// FreeBSD descriptor wait calls share an absolute deadline across retries.
// The caller owns signal mask changes and retains the original register frame.
enum IOWait {
    static func scan(_ r: UserFrame, fs: inout Filesystem, deadline: inout UInt64?,
                     now: UInt64, hz: UInt64) -> ResultCode? {
        let polling = r.x8 == 209 || r.x8 == 545
        if deadline == nil {
            let seconds, fraction, units: UInt64
            if r.x8 == 209 {
                let ms = Int32(truncatingIfNeeded: r.x2)
                guard ms >= -1 else { return .error(22) }
                if ms == -1 { return scanPoll(r, fs: &fs, expired: false) }
                seconds = UInt64(ms) / 1000
                fraction = UInt64(ms) % 1000
                units = 1000
            } else {
                let address = polling ? r.x2 : r.x4
                if address == 0 {
                    if polling { return scanPoll(r, fs: &fs, expired: false) }
                    return scanSelect(r, fs: &fs, expired: false)
                }
                guard let time = UserSpace.read(address, 16, {
                    ($0.littleWord(at: 0), $0.littleWord(at: 8))
                }) else { return .error(14) }
                seconds = time.0
                fraction = time.1
                units = r.x8 == 93 ? 1_000_000 : 1_000_000_000
            }
            guard seconds <= Int64.max, fraction < units else { return .error(22) }
            if seconds == 0 && fraction == 0 {
                deadline = now
            } else {
                // At the maximum supported frequency the product and the
                // round-up adjustment fit in UInt64 for all three time units.
                guard (1000...16_000_000_000).contains(hz) else { return .error(5) }
                let ticks = (fraction * hz + units - 1) / units
                guard ticks <= UInt64.max - now,
                      seconds <= (UInt64.max - now - ticks) / hz else { return .error(22) }
                deadline = now + seconds * hz + ticks
            }
        }
        guard let deadline else { return .error(22) }
        let expired = now >= deadline
        return polling ? scanPoll(r, fs: &fs, expired: expired) : scanSelect(r, fs: &fs, expired: expired)
    }

    private static func scanPoll(_ r: UserFrame, fs: inout Filesystem, expired: Bool) -> ResultCode? {
        let result = fs.poll(r)
        if case .value(0) = result, !expired { return nil }
        return result
    }

    private static func scanSelect(_ r: UserFrame, fs: inout Filesystem, expired: Bool) -> ResultCode? {
        let nfds = Int(Int32(truncatingIfNeeded: r.x0))
        guard (0...1024).contains(nfds) else { return .error(22) }
        if nfds == 0 { return expired ? .value(0) : nil }
        let addresses: InlineArray<3, UInt64> = [r.x1, r.x2, r.x3]
        // LP64 fd_set contains up to sixteen words. Work on a snapshot
        // so overlapping user buffers and blocked retries keep their inputs.
        let words = (nfds + 63) / 64
        let bytes = UInt64(words * 8)
        var masks = InlineArray<48, UInt64>(repeating: 0)
        for i in 0..<3 where addresses[i] != 0 {
            guard UserSpace.read(addresses[i], bytes, { data -> Void in
                for w in 0..<words { masks[i * 16 + w] = data.littleWord(at: w * 8) }
                masks[i * 16 + words - 1] &= UInt64.max >> (words * 64 - nfds)
            }) != nil else { return .error(14) }
        }
        // sys/kern/sys_generic.c, select's three poll masks.
        let events: InlineArray<3, UInt16> = [0x58, 0x1c, 0x88]
        var total: UInt64 = 0
        for w in 0..<words {
            var pending = masks[w] | masks[16 + w] | masks[32 + w]
            while pending != 0 {
                let index = pending.trailingZeroBitCount
                let fd = w * 64 + index
                let bit: UInt64 = 1 << index
                pending &= pending - 1
                var requested: UInt16 = 0
                for i in 0..<3 where masks[i * 16 + w] & bit != 0 { requested |= events[i] }
                guard let ready = fs.readiness(fd, requested) else { return .error(4) }
                if ready & 0x20 != 0 { return .error(fs.eventDenied(fd) ? 93 : 9) }
                for i in 0..<3 where masks[i * 16 + w] & bit != 0 {
                    if ready & events[i] != 0 { total += 1 }
                    else { masks[i * 16 + w] &= ~bit }
                }
            }
        }
        if total == 0 && !expired { return nil }
        for i in 0..<3 where addresses[i] != 0 {
            guard UserSpace.write(addresses[i], bytes, { data in
                for w in 0..<words { data.storeWord(masks[i * 16 + w], at: w * 8) }
            }) else { return .error(14) }
        }
        return .value(total)
    }
}
