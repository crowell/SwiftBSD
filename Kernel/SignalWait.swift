// FreeBSD 15.2 LP64 siginfo_t. Timer notices carry a timer ID and overrun
// count in place of the sender credentials. Only the kernel sets the code.
struct SignalNotice {
    static let user: UInt32 = 0x10001, queued: UInt32 = 0x10002, lwp: UInt32 = 0x10007
    static let timer: UInt32 = 0x10003, message: UInt32 = 0x10005
    var code: UInt32 = 0
    fileprivate var number: UInt32 = 0
    private var source: UInt32 = 0
    private var detail: UInt32 = 0
    var value: UInt64 = 0

    init() {}
    init(_ code: UInt32, from process: borrowing Process, value: UInt64 = 0) {
        self.code = code
        source = UInt32(truncatingIfNeeded: process.pid)
        detail = UInt32(truncatingIfNeeded: process.credentials.realUID)
        self.value = value
    }

    init(child: borrowing Process, status: UInt16, exitValue: UInt32) {
        let signal = status & 0x7f
        self.init(signal == 0 ? 1 : 2, from: child, value: signal == 0 ? UInt64(exitValue) : UInt64(signal))
    }

    // CLD_EXITED and CLD_KILLED store si_status alongside si_uid.
    fileprivate var child: UInt64? { code == 1 || code == 2 ? UInt64(source) : nil }
    var uidAndStatus: UInt64 { UInt64(uid) | (child == nil ? 0 : value << 32) }
    var payload: UInt64 { child == nil ? value : 0 }

    init(mqd: UInt32, value: UInt64) {
        code = Self.message
        source = mqd
        self.value = value
    }

    init(timer: UInt32, value: UInt64, count: UInt64) {
        code = Self.timer
        source = timer
        self.value = value
        overrun(count - 1)
    }

    fileprivate mutating func overrun(_ extra: UInt64) {
        detail += UInt32(min(extra, UInt64(Int32.max) - UInt64(detail)))
    }

    var timerID: UInt32? { code == Self.timer ? source : nil }
    var timerInfo: UInt64 { code == Self.timer ? UInt64(source) | UInt64(detail) << 32 : 0 }
    var reason: UInt64 { code == Self.message ? UInt64(source) : timerInfo }
    var uid: UInt32 { code == Self.timer ? 0 : detail }
    var origin: UInt64 { code == Self.timer || code == Self.message ? UInt64(code) : UInt64(code) | UInt64(source) << 32 }

    func store(_ signo: UInt64, at address: UInt64) -> Bool {
        UserSpace.write(address, 80) { bytes in
            bytes.update(repeating: 0)
            bytes.storeWord(signo, at: 0)
            bytes.storeWord(origin, at: 8)
            bytes.storeWord(uidAndStatus, at: 16)
            bytes.storeWord(payload, at: 32)
            bytes.storeWord(reason, at: 40)
        }
    }
}

// Fixed bounds per thread and per process. The signal mask is the fast
// path for sigpending and delivery. Preserve FIFO order within a number.
// Like FreeBSD sigqueue_add, ordinary signals can fall back to a coalesced
// bit on exhaustion. An explicit sigqueue must report EAGAIN instead.
struct PendingSignals {
    // Each process owns at most 29 distinct POSIX timer notifications.
    // Keep space for these even when all 32 ordinary entries are occupied.
    private var entries = InlineArray<61, SignalNotice>(repeating: SignalNotice())
    private var count = 0
    private var coalesced = SignalState.Mask()
    private(set) var mask = SignalState.Mask()

    mutating func add(_ signal: UInt64, _ notice: SignalNotice) -> Bool {
        if notice.code == 0 || signal == 9 || signal == 17 {
            coalesced.insert(signal)
        } else if count < RealtimeCapacity.queuedSignals || (notice.timerID != nil && count < entries.count) {
            entries[count] = notice
            entries[count].number = UInt32(signal)
            count += 1
        } else if notice.code == SignalNotice.queued {
            return false
        } else {
            coalesced.insert(signal)
        }
        mask.insert(signal)
        return true
    }

    mutating func take(_ signal: UInt64) -> SignalNotice {
        var item: SignalNotice?
        if coalesced.contains(signal) {
            coalesced.remove(signal)
            item = SignalNotice()
        }
        var write = 0
        mask.remove(signal)
        for i in 0..<count {
            if entries[i].number == signal {
                if item == nil { item = entries[i]; continue }
                mask.insert(signal)
            }
            if write != i { entries[write] = entries[i] }
            write += 1
        }
        count = write
        return item ?? SignalNotice()
    }

    mutating func reap(_ pid: UInt64) {
        guard mask.contains(20) else { return }
        if !coalesced.contains(20) { mask.remove(20) }
        var n = 0
        for i in 0..<count {
            if entries[i].number == 20 {
                if entries[i].child == pid { continue }
                mask.insert(20)
            }
            if i != n { entries[n] = entries[i] }
            n += 1
        }
        count = n
    }

    mutating func remove(_ signal: UInt64) {
        guard mask.contains(signal) else { return }
        coalesced.remove(signal)
        mask.remove(signal)
        var write = 0
        for i in 0..<count where entries[i].number != signal {
            if write != i { entries[write] = entries[i] }
            write += 1
        }
        count = write
    }

    // Each timer can have just one queued notification. Deleting it must
    // leave other timers and ordinary signals of the same number untouched.
    mutating func updateTimer(_ id: UInt32, extra: UInt64?) -> Bool {
        for i in 0..<count where entries[i].timerID == id {
            if let extra { entries[i].overrun(extra) }
            else {
                let signal = UInt64(entries[i].number)
                count -= 1
                for j in i..<count { entries[j] = entries[j + 1] }
                if !coalesced.contains(signal) {
                    mask.remove(signal)
                    for j in 0..<count where entries[j].number == signal { mask.insert(signal) }
                }
            }
            return true
        }
        return false
    }
}

extension SignalState {
    // The scheduler retains the copied mask and deadline across sleeps.
    // Do not load user pointers while delivering to a suspended process.
    mutating func wait(_ r: UserFrame, set: inout Mask?, deadline: inout UInt64?) -> ResultCode? {
        var interval: (UInt64, UInt64)?
        if set == nil {
            if r.x8 == 345 && r.x2 != 0 {
                guard let value = UserSpace.read(r.x2, 16, {
                    ($0.littleWord(at: 0), $0.littleWord(at: 8))
                }) else { return .error(14) }
                interval = value
            }
            guard let requested = UserSpace.read(r.x0, 16, {
                Mask(lo: $0.littleWord(at: 0) & ~Mask.unmaskable, hi: $0.littleWord(at: 8))
            }) else { return .error(14) }
            set = requested
        }

        guard let requested = set else { return .error(22) }
        if let number = matching(requested) {
            let notice = take(number)
            if r.x8 == 429 {
                return UserSpace.write(r.x1, 4) { $0.put(0, number, width: 4) } ? .value(0) : .error(14)
            }
            if r.x1 != 0 && !notice.store(number, at: r.x1) { return .error(14) }
            return .value(number)
        }

        // POSIX: matching pending signals take precedence over an invalid
        // timespec. A negative interval is already expired on FreeBSD.
        if let (seconds, nanos) = interval {
            guard nanos < 1_000_000_000 else { return .error(22) }
            if seconds > Int64.max || (seconds == 0 && nanos == 0) { return .error(35) }
            let hz = SystemInfo.frequency
            guard hz > 0 && hz <= 16_000_000_000 else { return .error(5) }
            let now = clock_ticks()
            let fraction = (nanos * hz + 999_999_999) / 1_000_000_000
            // FreeBSD treats very long intervals as untimed.
            if seconds < UInt64(Int32.max / 2), fraction <= UInt64.max - now,
               seconds <= (UInt64.max - now - fraction) / hz {
                deadline = now + seconds * hz + fraction
            }
        }
        if let deadline, clock_ticks() >= deadline { return .error(35) }
        if ready { return .error(4) }
        return nil
    }
}
