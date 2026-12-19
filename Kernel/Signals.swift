// FreeBSD LP64 signal masks, dispositions and coalesced standard signals.
// Frames travel through a read-only, executable trampoline in user mode.
struct SignalState {
    struct Mask {
        var lo: UInt64 = 0
        var hi: UInt64 = 0
        static let unmaskable: UInt64 = (1 << 8) | (1 << 16) // KILL, STOP
        func contains(_ signal: UInt64) -> Bool {
            guard signal > 0, signal <= 128 else { return false }
            return (signal <= 64 ? lo : hi) & (1 << ((signal - 1) & 63)) != 0
        }
        mutating func insert(_ signal: UInt64) {
            if signal <= 64 { lo |= 1 << (signal - 1) }
            else { hi |= 1 << (signal - 65) }
        }
        mutating func remove(_ signal: UInt64) {
            if signal <= 64 { lo &= ~(1 << (signal - 1)) }
            else { hi &= ~(1 << (signal - 65)) }
        }
    }
    // Per-thread sigaltstack. Derive SS_ONSTACK from the interrupted SP,
    // including nested handlers and returns that bypass the trampoline.
    struct AlternateStack {
        private var base: UInt64 = 0
        private var size: UInt64 = 0
        private var enabled = false

        func snapshot(_ sp: UInt64) -> (base: UInt64, size: UInt64, flags: UInt64) {
            let inside = sp >= base && sp - base < size
            return (base, size, enabled ? (inside ? 1 : 0) : 4)
        }

        mutating func configure(_ r: UserFrame) -> ResultCode {
            let old = snapshot(r.sp)
            if r.x0 != 0 {
                guard let (address, length, flags) = UserSpace.read(r.x0, 24, {
                    ($0.littleWord(at: 0), $0.littleWord(at: 8), $0.littleWord(at: 16) & 0xffff_ffff)
                }) else { return .error(14) }
                guard old.flags != 1 else { return .error(1) } // EPERM
                guard flags == 0 || flags == 4 else { return .error(22) }
                if flags == 0 {
                    #if arch(arm64)
                    let minimum: UInt64 = 4096
                    #else
                    let minimum: UInt64 = 2048
                    #endif
                    guard length >= minimum else { return .error(12) } // ENOMEM
                    // Pages may be mapped later. Check the actual frame at delivery.
                    guard UserSpace.addressRange(address, length) else { return .error(22) }
                    base = address
                    size = length
                }
                enabled = flags == 0
            }
            // Like FreeBSD, disabling preserves the last extent. Commit the
            // new settings before copying out the snapshot, even for aliases.
            if r.x1 != 0 && !UserSpace.write(r.x1, 24, {
                $0.storeWord(old.base, at: 0)
                $0.storeWord(old.size, at: 8)
                $0.storeWord(old.flags, at: 16)
            }) { return .error(14) }
            return .value(0)
        }
    }

    var alternate = AlternateStack()

    private struct Action {
        var handler: UInt64 = 0
        var flags: UInt64 = 0
        var mask = Mask()
    }
    private var actions = InlineArray<128, Action>(repeating: Action())
    var block = Mask()
    // Per-thread pointer to the user counter used by rtld and libthr.
    // Inherited by fork. A new pthread registers its own word.
    var fastBlock: UInt64?
    var pending = PendingSignals()
    // Set lazily on the first kevent registration. Process kqueues
    // observe signals posted to any thread of this process.
    var kqueueOwner: UInt64 = 0
    var timers = PosixTimers()
    // Unlike a pthread_kill notification, a process signal blocked by
    // every thread remains available to the first thread to unblock it.
    private var shared = PendingSignals()
    private var all: Mask {
        Mask(lo: pending.mask.lo | shared.mask.lo, hi: pending.mask.hi | shared.mask.hi)
    }

    func matching(_ requested: Mask) -> UInt64? {
        let lo = all.lo & requested.lo, hi = all.hi & requested.hi
        if lo != 0 { return UInt64(lo.trailingZeroBitCount + 1) }
        if hi != 0 { return UInt64(hi.trailingZeroBitCount + 65) }
        return nil
    }

    mutating func take(_ signal: UInt64) -> SignalNotice {
        let notice = pending.mask.contains(signal) ? pending.take(signal) : shared.take(signal)
        if let id = notice.timerID { timers.accept(id, overrun: notice.timerInfo >> 32) }
        return notice
    }

    mutating func reap(_ pid: UInt64) {
        pending.reap(pid)
        shared.reap(pid)
    }

    mutating func updateTimer(_ id: UInt32, extra: UInt64?) -> Bool {
        pending.updateTimer(id, extra: extra) || shared.updateTimer(id, extra: extra)
    }
    var saved: Mask?

    func ignored(_ signal: UInt64) -> Bool {
        let handler = actions.span[Int(signal - 1)].handler
        if handler != 0 { return handler == 1 }
        switch signal {
        case 16, 19, 20, 28, 29: return true
        default: return false
        }
    }

    private mutating func remove(_ signal: UInt64) {
        pending.remove(signal)
        shared.remove(signal)
    }

    var ready: Bool {
        (all.lo & ~block.lo) != 0 || (all.hi & ~block.hi) != 0
    }

    static func stops(_ signal: UInt64) -> Bool {
        signal == 17 || signal == 18 || signal == 21 || signal == 22
    }

    var wantsJobEvents: Bool { actions[19].flags & 8 == 0 } // !SA_NOCLDSTOP

    // A default stop must leave any interrupted sleep or I/O intact.
    // If blocked or caught, let the usual signal delivery path handle it.
    mutating func takeStop(_ signal: UInt64) -> Bool {
        guard Self.stops(signal), actions[Int(signal - 1)].handler == 0,
              block.lo & (1 << (signal - 1)) == 0 else { return false }
        Kqueue.postSignal(signal, to: kqueueOwner)
        remove(19)
        remove(signal)
        return true
    }

    @discardableResult
    mutating func post(_ signal: UInt64, deferred: Bool = false, notice: SignalNotice = .init()) -> Bool {
        if signal == 19 {
            remove(17); remove(18); remove(21); remove(22)
        } else if Self.stops(signal) {
            remove(19)
        }
        guard signal > 0, signal <= 128 else { return true }
        if ignored(signal) {
            Kqueue.postSignal(signal, to: kqueueOwner)
            return true
        }
        let accepted = deferred ? shared.add(signal, notice) : pending.add(signal, notice)
        if accepted { Kqueue.postSignal(signal, to: kqueueOwner) }
        return accepted
    }

    mutating func onFork(dropCaught: Bool = false) {
        if dropCaught { resetCaught() }
        kqueueOwner = 0
        pending = PendingSignals()
        shared = PendingSignals()
        timers = PosixTimers()
        saved = nil
    }

    mutating func suspend(_ address: UInt64) -> ResultCode? {
        guard let mask = UserSpace.read(address, 16, {
            Mask(lo: $0.littleWord(at: 0) & ~Mask.unmaskable, hi: $0.littleWord(at: 8))
        }) else { return .error(14) }
        saved = block
        block = mask
        return nil
    }

    // On an ordinary pselect/ppoll return, reinstate the original mask.
    // On signal interruption deliver() transfers it to the signal frame.
    mutating func resumeMask() {
        if let saved { block = saved }
        saved = nil
    }

    private var nextSignal: UInt64 {
        let lo = all.lo & ~block.lo
        let forced = lo & Mask.unmaskable
        let next = forced == 0 ? lo : forced
        return UInt64(next != 0 ? next.trailingZeroBitCount + 1 :
                      (all.hi & ~block.hi).trailingZeroBitCount + 65)
    }

    var restartsIO: Bool {
        guard ready else { return false }
        let action = actions[Int(nextSignal - 1)]
        return action.handler > 1 && action.flags & 2 != 0 // SA_RESTART
    }

    // Count a caught signal only after installing its user frame. A deferred
    // or ignored signal, trace stop or default action does not run a handler.
    enum Delivery { case none, caught, action(UInt16) }

    // A trace stop consumes a pending signal once. A parent can suppress
    // that signal or pass the original notification through unchanged.
    var traceNotice: SignalNotice?

    mutating func resumeTraced(_ r: inout UserFrame, signal: UInt64) -> Delivery {
        guard let notice = traceNotice else { return .none }
        traceNotice = nil
        if ignored(signal) { return .none }
        if let fatal = install(&r, signal, notice) { return .action(fatal) }
        return .caught
    }

    mutating func deliver(_ r: inout UserFrame, traced: Bool = false) -> Delivery {
        while ready {
            let lo = all.lo & ~block.lo
            // Check the word only with a deliverable signal and with this
            // thread's address space active. SIGKILL and SIGSTOP bypass it.
            if let address = fastBlock, lo & Mask.unmaskable == 0 {
                guard let value = blockWord(address) else { fastBlock = nil; return .action(11) }
                if value & ~0xf != 0 {
                    guard UserSpace.write(address, 4, { $0.put(0, UInt64(value | 1), width: 4) }) else {
                        fastBlock = nil
                        return .action(11)
                    }
                    return .none
                }
            }
            let signal = nextSignal
            let notice = take(signal)
            if traced && signal != 9 {
                traceNotice = notice
                return .action(UInt16(signal))
            }
            if ignored(signal) { continue }
            if let fatal = install(&r, signal, notice) { return .action(fatal) }
            return .caught
        }
        return .none
    }

    // A synchronous trap belongs to the faulting thread. It cannot be
    // deferred by sigfastblock or coalesced with a queued notification.
    mutating func fault(_ r: inout UserFrame, _ signal: UInt16, code: UInt32,
                        address: UInt64) -> UInt16? {
        let number = UInt64(signal)
        guard !block.contains(number), !ignored(number) else { return signal }
        var notice = SignalNotice()
        notice.code = code
        return install(&r, number, notice, faultAddress: address)
    }

    private mutating func install(_ r: inout UserFrame, _ signal: UInt64, _ notice: SignalNotice,
                                 faultAddress: UInt64 = 0) -> UInt16? {
        let index = Int(signal - 1)
        let action = actions[index]
        if action.handler == 0 { return UInt16(signal) }
        let old = saved ?? block
        saved = nil
        let stack = alternate.snapshot(r.sp)
        let switchStack = action.flags & 1 != 0 && stack.flags == 0 // SA_ONSTACK
        guard SignalFrame.deliver(&r, handler: action.handler, signal: signal,
                                  maskLo: old.lo, maskHi: old.hi, trampoline: UserSpace.trampoline,
                                  stack: stack, alternateTop: switchStack ? stack.base + stack.size : nil,
                                  origin: notice.origin, uid: notice.uidAndStatus, value: notice.payload,
                                  timer: notice.reason, faultAddress: faultAddress)
        else { return 11 }
        if action.flags & 4 != 0 { actions[index] = Action() }
        block.lo |= action.mask.lo
        block.hi |= action.mask.hi
        if action.flags & 16 == 0 { block.insert(signal) }
        return nil
    }

    // FreeBSD kern_context.c saves the outgoing context before reading the
    // incoming one. A successful restore must not overwrite return registers.
    mutating func context(_ r: inout UserFrame) -> ResultCode? {
        let signal = r.x8 == 417
        let address = r.x8 == 423 ? r.x1 : r.x0
        guard r.x0 != 0, address != 0 else { return .error(signal ? 14 : 22) }
        if r.x8 == 421 || r.x8 == 423 {
            let output = r.x0
            let onStack = alternate.snapshot(r.sp).flags == 1
            guard SignalFrame.capture(&r, address: output, maskLo: block.lo, maskHi: block.hi, onStack: onStack)
            else { return .error(14) }
            if r.x8 == 421 { return .value(0) }
        }
        guard let (lo, hi) = SignalFrame.restore(&r, address: address, signal: signal)
        else { return .error(UserSpace.accessible(address, SignalFrame.copySize) ? 22 : 14) }
        block = Mask(lo: lo & ~Mask.unmaskable, hi: hi)
        return nil
    }

    private func blockWord(_ address: UInt64) -> UInt32? {
        UserSpace.read(address, 4) { bytes in
            var word: UInt32 = 0
            for i in 0..<4 { word |= UInt32(bytes[i]) << (8 * i) }
            return word
        }
    }

    // The scheduler joins all workers before this read/compare/write.
    // Never retain a borrowed user buffer across a yield.
    private mutating func fastBlockCall(_ r: UserFrame) -> ResultCode {
        let cmd = r.x0 & 0xffff_ffff
        switch cmd {
        case 1: // SETPTR registers the address without faulting it in
            guard fastBlock == nil else { return .error(16) }
            guard r.x1 & 3 == 0 else { return .error(22) }
            fastBlock = r.x1
        case 2, 3: // UNBLOCK, UNSETPTR
            guard let address = fastBlock else { return .error(22) }
            guard let word = blockWord(address) else { fastBlock = nil; return .error(14) }
            if cmd == 3 {
                guard word <= 1 else { return .error(16) }
                fastBlock = nil
            } else {
                guard word == 1 else { return .error(16) }
                guard UserSpace.write(address, 4, { $0.update(repeating: 0) }) else {
                    fastBlock = nil
                    return .error(14)
                }
            }
        default: return .error(22)
        }
        return .value(0)
    }

    mutating func onExec() {
        fastBlock = nil
        if timers.allocated {
            for id in 3..<32 { _ = updateTimer(UInt32(id), extra: nil) }
            timers = PosixTimers()
        }
        alternate = AlternateStack()
        resetCaught()
    }

    private mutating func resetCaught() {
        for i in 0..<actions.count where actions[i].handler != 1 { actions[i] = Action() }
    }

    mutating func call(_ r: UserFrame) -> ResultCode? {
        switch r.x8 {
        case 573: return fastBlockCall(r)
        case 53: return alternate.configure(r) // sigaltstack
        case 343: // sigpending
            return UserSpace.write(r.x0, 16) {
                $0.storeWord(all.lo, at: 0)
                $0.storeWord(all.hi, at: 8)
            } ? .value(0) : .error(14)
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
            if ignored(r.x0) { remove(r.x0) }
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
