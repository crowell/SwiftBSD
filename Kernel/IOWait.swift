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
                if ms < 0 { return scanPoll(r, fs: &fs, expired: false) }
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
        #if XFCE
        let capacity = 64
        #else
        let capacity = 19
        #endif
        let nfds = Int(Int32(truncatingIfNeeded: r.x0))
        guard (0...1024).contains(nfds) else { return .error(22) }
        if nfds == 0 { return expired ? .value(0) : nil }
        let addresses: InlineArray<3, UInt64> = [r.x1, r.x2, r.x3]
        var masks = InlineArray<3, UInt64>(repeating: 0)
        var output = InlineArray<3, UInt64>(repeating: 0)
        let bytes = UInt64((nfds + 63) / 64 * 8)
        for i in 0..<3 where addresses[i] != 0 {
            // All descriptors fit in the first LP64 fd_mask. Higher
            // requested bits are invalid, while bits past nfds are ignored.
            guard let input = UserSpace.read(addresses[i], bytes, { data in
                var selected: UInt64 = 0
                for fd in 0..<nfds where data[fd / 8] & (1 << (fd % 8)) != 0 {
                    if fd >= capacity { return UInt64.max }
                    selected |= 1 << fd
                }
                return selected
            }) else { return .error(14) }
            guard input != .max else { return .error(9) }
            masks[i] = input
        }
        // sys/kern/sys_generic.c, select's three poll masks.
        let events: InlineArray<3, UInt16> = [0x58, 0x1c, 0x88]
        var total: UInt64 = 0
        for fd in 0..<min(nfds, capacity) {
            let bit: UInt64 = 1 << fd
            var requested: UInt16 = 0
            for i in 0..<3 where masks[i] & bit != 0 { requested |= events[i] }
            if requested == 0 { continue }
            guard let ready = fs.readiness(fd, requested) else { return .error(4) }
            if ready & 0x20 != 0 { return .error(fs.eventDenied(fd) ? 93 : 9) }
            for i in 0..<3 where masks[i] & bit != 0 && ready & events[i] != 0 {
                output[i] |= bit
                total += 1
            }
        }
        // Preserve all input masks until ready or timed out. A retry can
        // therefore use the same syscall frame without copying kernel pointers.
        if total == 0 && !expired { return nil }
        for i in 0..<3 where addresses[i] != 0 {
            guard UserSpace.write(addresses[i], 8, { bytes in
                bytes.storeWord(output[i], at: 0)
            }) else { return .error(14) }
        }
        return .value(total)
    }
}
