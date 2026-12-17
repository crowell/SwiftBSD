// System V message queues are system-wide, independent of descriptors and
// process lifetime. Only the single-CPU scheduler changes these tables. Use
// FreeBSD 15.2's default limits and account for whole eight-byte segments.
struct SysVMessages {
    private static let maxBytes: UInt64 = 2048
    private static let nowait: UInt64 = 0o4000
    private static let noError: UInt64 = 0o10000

    // Preserve the type copied before a blocking send. A full generation,
    // not just the public 15-bit sequence, identifies a removed queue.
    struct Wait {
        let generation: UInt64
        let type: UInt64
    }

    enum Outcome {
        case done(ResultCode)
        case changed(ResultCode)
        case sleep(Wait)
    }

    private struct Queue {
        var generation: UInt64 = 0
        var key: UInt64 = 0
        var cuid: UInt64 = 0, cgid: UInt64 = 0
        var uid: UInt64 = 0, gid: UInt64 = 0, mode: UInt64 = 0
        var limit: UInt64 = 0, bytes: UInt64 = 0, count: UInt64 = 0
        var sender: UInt64 = 0, receiver: UInt64 = 0
        var sent: UInt64 = 0, received: UInt64 = 0, changed: UInt64 = 0

        var active: Bool { limit != 0 }
        var sequence: UInt64 { generation & 0x7fff }
        func id(_ index: Int) -> UInt64 { (sequence << 16) | UInt64(index) }

        func allows(_ required: UInt64, uid user: UInt64, groups: borrowing GroupSet) -> Bool {
            let bits: UInt64
            if user == 0 { bits = 0o600 }
            else if user == uid || user == cuid { bits = mode }
            else if groups.contains(gid) { bits = mode << 3 }
            else if groups.contains(cgid) { bits = mode << 3 }
            else { bits = mode << 6 }
            return bits & 0o600 & required == required
        }

        // LP64 msqid_ds, including the padded COMPAT_FREEBSD7 layout.
        // Never export pointers or uninitialized padding via IPC_STAT.
        func copyOut(_ address: UInt64, old: Bool) -> ResultCode {
            let width = old ? 2 : 4
            let offset = old ? 40 : 48
            return UserSpace.write(address, old ? 152 : 104) { b in
                b.update(repeating: 0)
                b.put(0, cuid, width: width)
                b.put(width, cgid, width: width)
                b.put(width * 2, uid, width: width)
                b.put(width * 3, gid, width: width)
                b.put(width * 4, mode, width: 2)
                b.put(width * 4 + 2, sequence, width: 2)
                b.put(old ? 16 : 24, key)
                b.put(offset, bytes)
                b.put(offset + 8, count)
                b.put(offset + 16, limit)
                b.put(offset + 24, sender, width: 4)
                b.put(offset + 28, receiver, width: 4)
                b.put(offset + 32, sent)
                b.put(88, received)
                b.put(old ? 104 : 96, changed)
            } ? .value(0) : .error(14)
        }
    }

    private struct Message {
        var queue = 0
        var type: UInt64 = 0
        var start = 0
        var length = 0
        var occupied: Int { (length + 7) & ~7 }
    }

    private var queues = InlineArray<40, Queue>(repeating: Queue())
    private var messages = InlineArray<40, Message>(repeating: Message())
    private var payload = InlineArray<16384, UInt8>(repeating: 0)
    private var count = 0
    private var used = 0

    // Keep the pool packed in arrival order. This bounds a dequeue's
    // copy cost to 16 KiB, with no allocation, linked lists or fragmentation.
    private mutating func remove(_ index: Int) {
        let m = messages[index]
        queues[m.queue].count -= 1
        queues[m.queue].bytes -= UInt64(m.length)
        used -= m.occupied
        count -= 1
        if m.occupied != 0 {
            for j in m.start..<used { payload[j] = payload[j + m.occupied] }
        }
        for j in index..<count {
            messages[j] = messages[j + 1]
            messages[j].start -= m.occupied
        }
    }

    private mutating func get(_ key: UInt64, flags: UInt64, uid: UInt64,
                              groups: borrowing GroupSet) -> ResultCode {
        if key != 0 { // IPC_PRIVATE always creates a fresh queue
            for i in 0..<queues.count where queues[i].active && queues[i].key == key {
                if flags & 0o3000 == 0o3000 { return .error(17) } // IPC_CREAT | IPC_EXCL
                guard queues[i].allows(flags & 0o700, uid: uid, groups: groups) else { return .error(13) }
                return .value(queues[i].id(i))
            }
            guard flags & 0o1000 != 0 else { return .error(2) }
        }
        for i in 0..<queues.count where !queues[i].active {
            let gid = groups.effective
            queues[i] = Queue(generation: queues[i].generation &+ 1, key: key,
                              cuid: uid, cgid: gid, uid: uid, gid: gid, mode: flags & 0o777,
                              limit: Self.maxBytes, changed: FileTime.now?.seconds ?? 0)
            return .value(queues[i].id(i))
        }
        return .error(28)
    }

    private mutating func control(_ r: UserFrame, index: Int, uid: UInt64,
                                  groups: borrowing GroupSet) -> Outcome {
        let cmd = r.x1 & 0xffff_ffff
        let old = r.x8 == 224
        var settings: (uid: UInt64, gid: UInt64, mode: UInt64, limit: UInt64)?
        if cmd == 1 { // IPC_SET copies in the whole struct before validating the ID.
            settings = UserSpace.read(r.x2, old ? 152 : 104) { b in
                let mask: UInt64 = old ? 0xffff : 0xffff_ffff
                return (b.littleWord(at: old ? 4 : 8) & mask, b.littleWord(at: old ? 6 : 12) & mask,
                        b.littleWord(at: old ? 8 : 16) & 0o777, b.littleWord(at: old ? 56 : 64))
            }
            guard settings != nil else { return .done(.error(14)) }
        }
        guard index < queues.count, queues[index].active,
              queues[index].id(index) == r.x0 & 0xffff_ffff else { return .done(.error(22)) }
        let q = queues[index]
        if cmd == 2 { // IPC_STAT
            guard q.allows(0o400, uid: uid, groups: groups) else { return .done(.error(13)) }
            return .done(q.copyOut(r.x2, old: old))
        }
        guard cmd == 0 || cmd == 1 else { return .done(.error(22)) }
        guard uid == 0 || uid == q.uid || uid == q.cuid else { return .done(.error(13)) }
        if let s = settings {
            guard s.limit > 0 else { return .done(.error(22)) }
            guard s.limit <= q.limit || uid == 0 else { return .done(.error(1)) }
            queues[index].uid = s.uid
            queues[index].gid = s.gid
            queues[index].mode = s.mode
            queues[index].limit = min(s.limit, Self.maxBytes)
            queues[index].changed = FileTime.now?.seconds ?? 0
        } else { // IPC_RMID
            var j = count
            while j > 0 {
                j -= 1
                if messages[j].queue == index { remove(j) }
            }
            queues[index] = Queue(generation: q.generation)
        }
        return .changed(.value(0))
    }

    private mutating func send(_ r: UserFrame, index: Int, type: UInt64, pid: UInt64) -> Outcome {
        let q = queues[index]
        guard r.x2 <= q.limit else { return .done(.error(22)) }
        let m = Message(queue: index, type: type, start: used, length: Int(r.x2))
        if count == messages.count || used + m.occupied > payload.count || q.bytes + r.x2 > q.limit {
            return r.x3 & Self.nowait != 0 ? .done(.error(35)) :
                .sleep(Wait(generation: q.generation, type: type))
        }
        guard type > 0 && type <= Int64.max else { return .done(.error(22)) }
        if m.length > 0 {
            // The type word was already validated on entry. The payload
            // itself is copied only after resources become available.
            guard UserSpace.read(r.x1 + 8, r.x2, { data -> Void in
                for j in 0..<m.length { payload[m.start + j] = data[j] }
            }) != nil else { return .done(.error(14)) }
        }
        messages[count] = m
        count += 1
        used += m.occupied
        queues[index].count += 1
        queues[index].bytes += r.x2
        queues[index].sender = pid
        queues[index].sent = FileTime.now?.seconds ?? 0
        return .changed(.value(0))
    }

    private mutating func receive(_ r: UserFrame, index: Int, pid: UInt64) -> Outcome {
        let selector = Int64(bitPattern: r.x3)
        for j in 0..<count where messages[j].queue == index {
            let m = messages[j]
            // FreeBSD chooses the first qualifying message for a negative selector.
            guard selector == 0 || r.x3 == m.type ||
                  (selector < 0 && m.type <= selector.magnitude) else { continue }
            if r.x2 < m.length && r.x4 & Self.noError == 0 { return .done(.error(7)) }
            let length = min(r.x2, UInt64(m.length))
            let copied = UserSpace.write(r.x1, 8 + length) { data in
                data.put(0, m.type)
                for k in 0..<Int(length) { data[8 + k] = payload[m.start + k] }
            }
            // As on FreeBSD, a fault during copyout consumes the message.
            remove(j)
            queues[index].receiver = pid
            queues[index].received = FileTime.now?.seconds ?? 0
            return .changed(copied ? .value(length) : .error(14))
        }
        return r.x4 & Self.nowait != 0 ? .done(.error(83)) :
            .sleep(Wait(generation: queues[index].generation, type: 0))
    }

    mutating func call(_ request: UserFrame, pid: UInt64, uid: UInt64,
                       groups: borrowing GroupSet, retry: Wait?) -> Outcome {
        var r = request
        if r.x8 == 170 { // msgsys: the four pre-FreeBSD 8 operations
            let which = r.x0 & 0xffff_ffff
            guard which < 4 else { return .done(.error(22)) }
            r.x8 = 224 + which
            r.x0 = r.x1
            r.x1 = r.x2
            r.x2 = r.x3
            r.x3 = r.x4
            r.x4 = r.x5
        }
        if r.x8 == 225 {
            let key = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: r.x0)))
            return .done(get(key, flags: r.x1, uid: uid, groups: groups))
        }
        let index = Int(r.x0 & 0xffff)
        if r.x8 == 224 || r.x8 == 511 { return control(r, index: index, uid: uid, groups: groups) }
        var type = retry?.type ?? 0
        if r.x8 == 226 && retry == nil {
            guard let word = UserSpace.read(r.x1, 8, { $0.littleWord(at: 0) }) else {
                return .done(.error(14))
            }
            type = word
        }
        guard index < queues.count, queues[index].active, queues[index].id(index) == r.x0 & 0xffff_ffff,
              retry == nil || retry?.generation == queues[index].generation else {
            return .done(.error(retry == nil ? 22 : 82)) // EINVAL vs EIDRM
        }
        let sending = r.x8 == 226
        guard queues[index].allows(sending ? 0o200 : 0o400, uid: uid, groups: groups) else {
            return .done(.error(13))
        }
        return sending ? send(r, index: index, type: type, pid: pid) : receive(r, index: index, pid: pid)
    }
}
