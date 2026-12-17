// FreeBSD LP64 signal-disposition and mask state. Delivery of asynchronous
// signals is separate and is not yet supported.
struct SignalState {
    private struct Mask {
        var lo: UInt64 = 0
        var hi: UInt64 = 0
        static let unmaskable: UInt64 = (1 << 8) | (1 << 16) // KILL, STOP
    }
    private struct Action {
        var handler: UInt64 = 0
        var flags: UInt64 = 0
        var mask = Mask()
    }
    private var actions = InlineArray<128, Action>(repeating: Action())
    private var block = Mask()

    mutating func onExec() {
        for i in 0..<actions.count where actions[i].handler != 1 { actions[i] = Action() }
    }

    mutating func call(_ r: UserFrame) -> ResultCode? {
        switch r.x8 {
        case 340: // sigprocmask
            var next = block
            if r.x1 != 0 {
                guard let bits = UserSpace.read(r.x1, 16, {
                    Mask(lo: $0.littleWord(at: 0), hi: $0.littleWord(at: 8))
                }) else { return .error(14) }
                switch r.x0 {
                case 1:
                    next.lo |= bits.lo
                    next.hi |= bits.hi
                case 2:
                    next.lo &= ~bits.lo
                    next.hi &= ~bits.hi
                case 3: next = bits
                default: return .error(22)
                }
                next.lo &= ~Mask.unmaskable
            }
            if r.x2 != 0 && !UserSpace.write(r.x2, 16, {
                $0.storeWord(block.lo, at: 0)
                $0.storeWord(block.hi, at: 8)
            }) { return .error(14) }
            block = next
            return .value(0)
        case 416: // sigaction
            guard r.x0 > 0 && r.x0 <= 128 else { return .error(22) }
            let index = Int(r.x0 - 1)
            let old = actions[index]
            var next = old
            if r.x1 != 0 {
                guard let entry = UserSpace.read(r.x1, 32, { bytes in
                    Action(handler: bytes.littleWord(at: 0),
                           flags: bytes.littleWord(at: 8) & 0xffff_ffff,
                           mask: Mask(lo: bytes.littleWord(at: 12) & ~Mask.unmaskable,
                                      hi: bytes.littleWord(at: 20)))
                }) else { return .error(14) }
                if (r.x0 == 9 || r.x0 == 17) && entry.handler != 0 { return .error(22) }
                next = entry
            }
            if r.x2 != 0 && !UserSpace.write(r.x2, 32, {
                $0.storeWord(old.handler, at: 0)
                $0.storeWord(old.flags, at: 8)
                $0.storeWord(old.mask.lo, at: 12)
                $0.storeWord(0, at: 24)
                $0.storeWord(old.mask.hi, at: 20)
            }) { return .error(14) }
            actions[index] = next
            return .value(0)
        default: return nil
        }
    }
}

extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}
