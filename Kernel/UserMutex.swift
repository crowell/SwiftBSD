// FreeBSD LP64 _umtx_op (454). One waiter per thread, owned by Scheduler.
// On a single core, compare, modify and enqueue run without a user-mode
// interleaving. No user address or span is dereferenced by the wake callback.
struct UserMutex {
    fileprivate enum Queue { case word, mutex, condition, semaphore, reader, writer }
    struct Key: Equatable {
        fileprivate let address: UInt64
        fileprivate let queue: Queue
        private let generation: UInt64
        var shared: Bool { generation != 0 }
        init(_ address: UInt64) { self.init(address, .word) }
        fileprivate init(_ address: UInt64, _ queue: Queue, generation: UInt64 = 0) {
            self.address = address
            self.generation = generation
            self.queue = queue
        }
    }

    // Return the number of blocked peers for this key BEFORE
    // waking up to 'count' of them. A count of zero is a query.
    typealias Wake = (Key, Int) -> Int
    private(set) var key: Key?
    private(set) var deadline: UInt64?
    private(set) var realtime = false
    private var interrupted: UInt64?
    private var remainder: UInt64?
    private static let contested: UInt64 = 0x8000_0000

    mutating func interrupt(_ errno: UInt64) { interrupted = errno }

    mutating func retime(_ ticks: UInt64) {
        if realtime { deadline = ticks }
    }

    private static func read(_ address: UInt64, _ size: UInt64 = 4) -> UInt64? {
        UserSpace.read(address, size) { bytes in
            var n: UInt64 = 0
            for i in 0..<bytes.count { n |= UInt64(bytes[i]) << (8 * i) }
            return n
        }
    }

    private static func store(_ address: UInt64, _ value: UInt64, _ size: UInt64 = 4) -> Bool {
        UserSpace.write(address, size) { bytes in
            for i in 0..<bytes.count { bytes[i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
    }

    // Old callers pass a timespec. New ones pass _umtx_time, optionally
    // followed by a timespec for the remainder of a relative sem_clockwait.
    private mutating func timeout(_ r: UserFrame, _ op: UInt64) -> ResultCode? {
        let cv = op == 8
        let extended = cv ? r.x2 & 8 != 0 : r.x3 > 16
        if cv && (r.x2 > 15 || (extended && r.x2 & 6 != 0)) { return .error(22) }
        if r.x4 == 0 { return cv && extended ? .error(22) : nil }
        guard let seconds = Self.read(r.x4, 8) else { return .error(14) }
        guard seconds <= Int64.max else { return .error(22) }
        var sleep = UserFrame()
        sleep.x8 = 244 // clock_nanosleep, using the scheduler's counter domain
        sleep.x2 = r.x4
        if extended {
            guard let options = Self.read(r.x4 + 16, 8) else { return .error(14) }
            sleep.x0 = options >> 32
            sleep.x1 = options & 1
            if op == 23 && sleep.x1 == 0 && r.x3 >= 40 { remainder = r.x4 + 24 }
        } else if cv {
            sleep.x1 = (r.x2 >> 1) & 1
            if r.x2 & 4 != 0 {
                guard r.x0 <= .max - 8, let id = Self.read(r.x0 + 8) else { return .error(14) }
                sleep.x0 = id
            }
        }
        deadline = 0 // already expired, but the operation can still succeed
        realtime = SystemInfo.wallSleep(sleep)
        let error = SystemInfo.sleepError(sleep) { deadline = $0; return 1 }
        return error == 0 ? nil : .error(error)
    }

    private mutating func park(_ token: Key) -> ResultCode? {
        if let deadline, clock_ticks() >= deadline { return .error(60) }
        key = token
        return nil
    }

    // The high bit tells libthr that a user-space unlock needs WAKE2.
    // WAIT differs from LOCK: userspace does its own acquiring CAS.
    private mutating func mutex(_ address: UInt64, _ op: UInt64, _ tid: UInt64,
                                _ flags: UInt64, _ wake: Wake) -> ResultCode? {
        let token = Key(address, .mutex)
        guard let pair = Self.read(address, 8) else {
            if op == 22 { _ = wake(token, .max) }
            return .error(14)
        }
        let options = op == 22 ? flags : pair >> 32
        guard options & 0x1c == 0 else { return .error(45) } // no PI, PP or robust lists
        let held = Self.contested
        let owner = pair & 0xffff_ffff
        let free = owner & ~held == 0
        switch op {
        case 4, 5, 17:
            if free {
                if op == 17 { return .value(0) }
                return Self.store(address, owner | tid) ? .value(0) : .error(14)
            }
            if op == 4 { return .error(16) }
            // A signal can arrive after unlock selected this waiter. Retry
            // acquisition first so a free mutex is not left without an owner.
            if let interrupted { return .error(interrupted) }
            guard Self.store(address, owner | held) else { return .error(14) }
            return park(token)
        case 6:
            guard owner & ~held == tid else { return .error(1) }
            let next: UInt64 = wake(token, 0) > 1 ? held : 0
            guard Self.store(address, next) else { return .error(14) }
        case 18:
            guard owner == held else { return .value(0) }
            if wake(token, 0) <= 1 && !Self.store(address, 0) { return .error(14) }
        default: // WAKE2: libthr already released. A third thread may now own it.
            let count = wake(token, 0)
            if count > 1 || (count == 1 && !free) {
                guard owner & held != 0 || Self.store(address, owner | held) else {
                    _ = wake(token, .max)
                    return .error(14)
                }
            }
            if !free { return .value(0) }
        }
        _ = wake(token, 1)
        return .value(0)
    }

    private mutating func condition(_ address: UInt64, _ op: UInt64, _ mutexAddress: UInt64,
                                    _ tid: UInt64, _ wake: Wake) -> ResultCode? {
        let token = Key(address, .condition)
        guard Self.read(address, 8) != nil else { return .error(14) }
        if op != 8 {
            let n = op == 9 ? 1 : Int.max
            if wake(token, 0) <= n && !Self.store(address, 0) { return .error(14) }
            _ = wake(token, n)
            return .value(0)
        }
        // Publish the flag and release the mutex as one scheduler operation.
        // libthr re-locks the mutex after return, including on timeout.
        guard Self.store(address, 1) else { return .error(14) }
        let result = mutex(mutexAddress, 6, tid, 0, wake)
        if case .value = result, park(token) == nil { return nil }
        if wake(token, 0) == 0 { _ = Self.store(address, 0) }
        if case .error = result { return result }
        return .error(60)
    }

    private mutating func semaphore(_ address: UInt64, _ op: UInt64, _ wake: Wake) -> ResultCode? {
        guard let pair = Self.read(address, 8) else { return .error(14) }
        let legacy = op < 23 // _usem has a separate waiter flag
        if legacy && Self.read(address + 8) == nil { return .error(14) }
        var token = Key(address, .semaphore)
        #if PACKAGES
        // USYNC_PROCESS_SHARED on _usem2. A fresh generation prevents
        // stale waits from matching a reused tmpfs slot after munmap.
        if !legacy, (pair >> 32) & 1 != 0, let file = UserSpace.temporaryWord(address) {
            guard UserSpace.accessible(address, 4, writing: true) else { return .error(14) }
            let generation = Filesystem.temporaryGeneration(file.index)
            guard generation != 0 else { return .error(12) }
            token = Key(file.offset, .semaphore, generation: generation)
        }
        #endif
        let count = legacy ? pair >> 32 : pair & 0x7fff_ffff
        if op == 19 || op == 23 {
            // libc decrements the count itself, including after a wake.
            if count != 0 { return .value(0) }
            guard Self.store(address, legacy ? 1 : Self.contested) else { return .error(14) }
            return park(token)
        }
        if wake(token, 0) == 1 && !Self.store(address, legacy ? 0 : count) { return .error(14) }
        _ = wake(token, 1)
        return .value(0)
    }

    // rw_state holds the owner/count and both waiter bits. Rebuild the
    // advisory blocked counts from actual peers, never from user input.
    private mutating func rwlock(_ address: UInt64, _ op: UInt64, _ flags: UInt64,
                                 _ wake: Wake) -> ResultCode? {
        guard let pair = Self.read(address, 8) else { return .error(14) }
        let readKey = Key(address, .reader), writeKey = Key(address, .writer)
        var readers = wake(readKey, 0), writers = wake(writeKey, 0)
        let prefer = (pair >> 32) & 2 != 0
        let writer = Self.contested
        let mask: UInt64 = 0x1fff_ffff
        var state = pair & (writer | mask)
        var result: ResultCode? = .value(0)
        var notify: Key?
        if op == 14 || interrupted != nil {
            if let interrupted {
                result = .error(interrupted)
            } else {
                guard state != 0 else { return .error(1) }
                state = state & writer != 0 ? 0 : state - 1
            }
            if readers > 0 && state & writer == 0 && (writers == 0 || prefer) {
                notify = readKey
                readers = 0
            } else if state == 0 && writers > 0 {
                notify = writeKey
                writers -= 1
            }
        } else if op == 12 && state & writer == 0 && (writers == 0 || prefer || flags & 2 != 0) {
            guard state < mask else { return .error(35) }
            state += 1
        } else if op == 13 && state == 0 {
            state = writer
        } else {
            if let deadline, clock_ticks() >= deadline { return .error(60) }
            if op == 12 { readers += 1 } else { writers += 1 }
            result = nil
        }
        if readers != 0 { state |= 0x2000_0000 }
        if writers != 0 { state |= 0x4000_0000 }
        guard UserSpace.write(address, 16, { bytes in
            bytes.storeWord((pair & 0xffff_ffff_0000_0000) | state, at: 0)
            bytes.storeWord(UInt64(readers) | UInt64(writers) << 32, at: 8)
        }) else { return .error(14) }
        if let notify { _ = wake(notify, notify == readKey ? .max : 1) }
        if result == nil { key = op == 12 ? readKey : writeKey }
        return result
    }

    // A nil result hands this exact syscall frame back to the scheduler.
    // Retry on wake or interruption in the original address space.
    mutating func call(_ r: UserFrame, tid: UInt64, wake: Wake) -> ResultCode? {
        let op = r.x1 & 0xffff_ffff
        let address = r.x0
        let retry = key != nil
        key = nil
        defer {
            interrupted = nil
            if key == nil { deadline = nil; remainder = nil; realtime = false }
        }
        if retry {
            if let error = interrupted {
                if op == 5 || op == 17 { return mutex(address, op, tid, r.x2, wake) }
                if op == 12 || op == 13 { return rwlock(address, op, r.x2, wake) }
                if op == 8 && wake(Key(address, .condition), 0) == 0 { _ = Self.store(address, 0) }
                if error == 4, let out = remainder, let deadline {
                    let hz = SystemInfo.frequency
                    let ticks = deadline - min(deadline, clock_ticks())
                    guard UserSpace.write(out, 16, { bytes in
                        bytes.storeWord(ticks / hz, at: 0)
                        bytes.storeWord((ticks % hz) * 1_000_000_000 / hz, at: 8)
                    }) else { return .error(14) }
                }
                return .error(error)
            }
            switch op {
            case 2, 8, 11, 15, 19, 23: return .value(0)
            default: break // lock operations must re-check the owner
            }
        } else {
            switch op {
            case 2, 5, 8, 11...13, 15, 17, 19, 23:
                if let error = timeout(r, op) { return error }
            default: break
            }
        }
        // AUTO_SHARE requires a writable mapping. The current VM provides
        // private mappings, so it resolves to the same key as THREAD_SHARE.
        if (op == 2 || op == 3 || op == 11) && !UserSpace.accessible(address, 1, writing: true) {
            return .error(14)
        }
        switch op {
        case 2, 11, 15: // WAIT, WAIT_UINT, WAIT_UINT_PRIVATE
            guard let n = Self.read(address, op == 2 ? 8 : 4) else { return .error(14) }
            return n == r.x2 ? park(Key(address)) : .value(0)
        case 3, 16: // WAKE, WAKE_PRIVATE
            _ = wake(Key(address), max(1, Int(Int32(truncatingIfNeeded: r.x2))))
            return .value(0)
        case 4...6, 17, 18, 22:
            return mutex(address, op, tid, r.x2, wake)
        case 8...10:
            return condition(address, op, r.x3, tid, wake)
        case 12...14:
            return rwlock(address, op, r.x2, wake)
        case 19, 20, 23, 24:
            return semaphore(address, op, wake)
        case 21: // NWAKE_PRIVATE, libthr's deferred notifications
            if r.x2 == 0 { return .value(0) }
            guard r.x2 <= 4096 else { return .error(22) }
            guard let done = UserSpace.read(address, r.x2 * 8, { addresses in
                for i in 0..<Int(r.x2) { _ = wake(Key(addresses.littleWord(at: i * 8)), .max) }
                return ResultCode.value(0)
            }) else { return .error(14) }
            return done
        case 27: // GET_MIN_TIMEOUT, no added delay
            return Self.store(r.x3, 0, 8) ? .value(0) : .error(14)
        case 0...28: return .error(45)
        default: return .error(22)
        }
    }
}
