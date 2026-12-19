// FreeBSD 15.2 sys/sys/aio.h and sys/kern/vfs_aio.c, LP64. Per-process
// file and memory AIO runs at a later kernel entry in the submitting address
// space. Only numeric user addresses survive the submission. Never keep a
// borrowed user span or resolve a possibly reused descriptor during service.
struct AsyncIO {
    struct Vector {
        var address: UInt64 = 0
        var length: UInt64 = 0
    }

    struct Request {
        let key: UInt64
        let fd: Int
        let operation: UInt32
        let offset: UInt64
        var slot = -1
        var vectors = InlineArray<8, Vector>(repeating: Vector())
        var count = 0
    }

    private struct Completion {
        let key: UInt64
        let slot: Int
        let result: ResultCode
    }

    private var queue = AsyncSlots<Request?>(repeating: nil)
    private var done = AsyncSlots<Completion?>(repeating: nil)
    private var queued = 0
    private var finished = 0
    private var initialized = false
    var pending: Bool { queued != 0 }

    // Fork starts with a new queue. Exit and successful exec drop references
    // even for completions that were never consumed by the application.
    mutating func discard() {
        for i in 0..<queued { Self.release(queue[i]!.slot) }
        for i in 0..<finished { Self.release(done[i]!.slot) }
        queued = 0
        finished = 0
        initialized = false
    }

    private static func release(_ slot: Int) {
        // LIO_MLOCK has no descriptor and never acquires a file slot.
        if slot >= 0 { Filesystem.releaseAIO(slot) }
    }

    private static func word(_ bytes: Span<UInt8>, _ start: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(bytes[start + i]) << (i * 8) }
        return value
    }

    // _aiocb_private stores long status, long error and a spare pointer.
    // The kernel queue remains authoritative regardless of user edits.
    private static func publish(_ key: UInt64, _ result: ResultCode) -> Bool {
        guard key <= UInt64.max - 160 else { return false }
        return UserSpace.write(key + 56, 16) { bytes in
            switch result {
            case .value(let n): bytes.put(0, n); bytes.put(8, 0)
            case .error(let e): bytes.put(0, .max); bytes.put(8, e)
            }
        }
    }

    private func status(_ key: UInt64) -> UInt64 {
        for i in 0..<queued where queue[i]?.key == key { return 36 } // EINPROGRESS
        for i in 0..<finished where done[i]?.key == key {
            if case .error(let e) = done[i]!.result { return e }
            return 0
        }
        // FreeBSD also exposes the submission error after a failed enqueue.
        guard initialized, key <= UInt64.max - 160 else { return 22 }
        return UserSpace.read(key + 56, 16) { bytes in
            Self.word(bytes, 0) == .max ? Self.word(bytes, 8) : 22
        } ?? 22
    }

    private mutating func submit(_ key: UInt64, op: UInt32, fs: borrowing Filesystem) -> ResultCode {
        initialized = true
        for i in 0..<queued where queue[i]?.key == key { return .error(22) }
        for i in 0..<finished where done[i]?.key == key { return .error(22) }
        func fail(_ e: UInt64) -> ResultCode {
            _ = Self.publish(key, .error(e))
            return .error(e)
        }
        guard queued + finished < queue.count else { return fail(35) }
        guard let (fd, offset, address, length, opcode, notify) = UserSpace.read(key, 160, { bytes in
            (Int(Int32(truncatingIfNeeded: Self.word(bytes, 0))), Self.word(bytes, 8),
             Self.word(bytes, 16), Self.word(bytes, 24), UInt32(truncatingIfNeeded: Self.word(bytes, 48)),
             UInt32(truncatingIfNeeded: Self.word(bytes, 80)))
        }) else { return .error(14) }
        guard notify == 0 else { return fail(notify == 1 || notify == 3 || notify == 4 ? 45 : 22) }
        let operation = op == 0 ? opcode : op
        let kind = operation & ~0x40 // LIO_FOFFSET
        if op == 0 && kind != 0 && kind != 1 && kind != 2 && kind != 5 && kind != 6 { return fail(22) }
        guard length <= Int.max else { return fail(22) }
        var job = Request(key: key, fd: fd, operation: operation, offset: offset)
        if kind & 4 != 0 {
            guard length <= job.vectors.count else { return fail(22) }
            job.count = Int(length)
            if length > 0 {
                guard let valid = UserSpace.read(address, length * 16, { vectors in
                    var remaining = UInt64(Int.max)
                    for i in 0..<job.count {
                        let n = Self.word(vectors, i * 16 + 8)
                        guard n <= remaining else { return false }
                        job.vectors[i] = Vector(address: Self.word(vectors, i * 16), length: n)
                        remaining -= n
                    }
                    return true
                }) else { return fail(14) }
                if !valid { return fail(22) }
            }
        } else if kind & 3 != 0 || kind == 32 {
            job.vectors[0] = Vector(address: address, length: length)
            job.count = 1
        }
        if kind != 32 {
            switch fs.retainAIO(fd, operation: kind) {
            case .error(let e): return fail(e)
            case .value(let slot): job.slot = Int(slot)
            }
        }
        if kind == 0 { return .value(0) } // LIO_NOP acquired no reference
        if kind & 3 != 0 && offset > Int.max {
            Self.release(job.slot)
            return fail(22)
        }
        guard Self.publish(key, .error(36)) else {
            Self.release(job.slot)
            return .error(14)
        }
        queue[queued] = job
        queued += 1
        return .value(0)
    }

    // All jobs are cancelable until serviced. Single-CPU transfers do not
    // yield inside the filesystem, so no competing cancellation can race
    // a partially completed write.
    private mutating func complete(_ job: borrowing Request, _ result: ResultCode) {
        done[finished] = Completion(key: job.key, slot: job.slot, result: result)
        finished += 1
    }

    mutating func service(limit: UInt64) {
        var i = 0
        while i < queued {
            let job = queue[i]!
            if i + 1 < queued, let next = queue[i + 1],
               let (first, second) = Filesystem.performAIOPair(job, next) {
                complete(job, first)
                complete(next, second)
                i += 2
                continue
            }
            if job.operation == 32 {
                let buffer = job.vectors[0]
                complete(job, UserSpace.lock(buffer.address, buffer.length, limit: limit))
            } else {
                complete(job, Filesystem.performAIO(job))
            }
            i += 1
        }
        queued = 0
    }

    private mutating func cancel(_ fd: Int, key: UInt64) -> ResultCode {
        var kept = 0
        for i in 0..<queued {
            let job = queue[i]!
            if job.slot >= 0 && job.fd == fd && (key == 0 || key == job.key) {
                complete(job, .error(85)) // ECANCELED
            } else {
                queue[kept] = job
                kept += 1
            }
        }
        let canceled = kept != queued
        queued = kept
        return .value(canceled ? 1 : 3) // AIO_CANCELED or AIO_ALLDONE
    }

    private mutating func reap(_ index: Int) -> ResultCode {
        let job = done[index]!
        finished -= 1
        for j in index..<finished { done[j] = done[j + 1] }
        Self.release(job.slot)
        _ = Self.publish(job.key, job.result)
        return job.result
    }

    private static func timeout(_ address: UInt64, deadline: inout UInt64?,
                                now: UInt64, hz: UInt64) -> UInt64? {
        if address == 0 || deadline != nil { return nil }
        guard let (seconds, nanos) = UserSpace.read(address, 16, { (word($0, 0), word($0, 8)) })
        else { return 14 }
        guard seconds <= Int.max, nanos < 1_000_000_000 else { return 22 }
        if seconds == 0 && nanos == 0 { deadline = now; return nil }
        guard (1000...16_000_000_000).contains(hz) else { return 5 }
        let fraction = (nanos * hz + 999_999_999) / 1_000_000_000
        guard fraction <= UInt64.max - now, seconds <= (UInt64.max - now - fraction) / hz else { return 22 }
        deadline = now + seconds * hz + fraction
        return nil
    }

    private mutating func list(_ r: UserFrame, fs: borrowing Filesystem, limit: UInt64) -> ResultCode {
        let suspend = r.x8 == 315
        let count = Int(UInt32(truncatingIfNeeded: suspend ? r.x1 : r.x2))
        let mode = UInt32(truncatingIfNeeded: r.x0)
        guard count <= queue.count, suspend || mode <= 1 else { return .error(22) }
        if !suspend && mode == 0 && r.x3 != 0 {
            guard let notify = UserSpace.read(r.x3, 80, { UInt32(truncatingIfNeeded: Self.word($0, 0)) })
            else { return .error(14) }
            if notify != 0 { return .error(45) }
        }
        var keys = AsyncSlots<UInt64>(repeating: 0)
        if count > 0 {
            guard UserSpace.read(suspend ? r.x0 : r.x1, UInt64(count * 8), { bytes in
                for i in 0..<count { keys[i] = Self.word(bytes, i * 8) }
                return true
            }) == true else { return .error(14) }
        }
        if suspend {
            guard initialized else { return .error(35) }
            // A completed member or no outstanding member already satisfies
            // the wait. Otherwise run the finite regular-file queue.
            var matched = false
            for i in 0..<count where keys[i] != 0 {
                for j in 0..<finished where done[j]?.key == keys[i] { return .value(0) }
                for j in 0..<queued where queue[j]?.key == keys[i] { matched = true }
            }
            if matched { service(limit: limit) }
            return .value(0)
        }
        initialized = true
        var error: UInt64 = 0
        for i in 0..<count where keys[i] != 0 {
            if case .error(let e) = submit(keys[i], op: 0, fs: fs) {
                if e != 35 { error = 5 } // EIO for a failed list member
                else if error == 0 { error = 35 }
            }
        }
        if mode == 1 { service(limit: limit) } // LIO_WAIT does not consume completions
        return error == 0 ? .value(0) : .error(error)
    }

    // A nil return means aio_waitcomplete is waiting for another thread's
    // submission. The scheduler retains the absolute timeout across retries.
    mutating func call(_ r: UserFrame, fs: borrowing Filesystem, deadline: inout UInt64?,
                       limit: UInt64, now: UInt64, hz: UInt64) -> ResultCode? {
        switch r.x8 {
        case 255: return submit(r.x0, op: 2, fs: fs)
        case 256: return submit(r.x0, op: 1, fs: fs)
        case 543: return submit(r.x0, op: 32, fs: fs)
        case 578: return submit(r.x0, op: 5, fs: fs)
        case 579: return submit(r.x0, op: 6, fs: fs)
        case 465:
            let op = UInt32(truncatingIfNeeded: r.x0)
            guard op == 0x80 || op == 0x0100_0000 else { return .error(22) }
            return submit(r.x1, op: op == 0x80 ? 8 : 24, fs: fs)
        case 257, 315:
            if r.x8 == 315, let e = Self.timeout(r.x2, deadline: &deadline, now: now, hz: hz) {
                return .error(e)
            }
            return list(r, fs: fs, limit: limit)
        case 314:
            for i in 0..<finished where done[i]?.key == r.x0 { return reap(i) }
            return .error(22)
        case 316:
            let fd = Int(Int32(truncatingIfNeeded: r.x0))
            if case .error(let e) = fs.retainAIO(fd, operation: 0) { return .error(e) }
            return cancel(fd, key: r.x1)
        case 317: return .value(status(r.x0))
        case 359:
            if let e = Self.timeout(r.x1, deadline: &deadline, now: now, hz: hz) { return .error(e) }
            initialized = true
            if finished == 0 { service(limit: limit) }
            let key = finished == 0 ? 0 : done[0]!.key
            guard UserSpace.write(r.x0, 8, { $0.put(0, key) }) else { return .error(14) }
            if finished > 0 { return reap(0) }
            if let end = deadline, now >= end { return .error(35) }
            return nil
        default: return .error(78)
        }
    }
}
