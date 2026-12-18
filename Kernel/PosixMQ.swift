// FreeBSD 15.2 uipc_mqueue.c. Reserve capacity at creation, so a writer
// with room in its queue never blocks on unrelated queues. The pool has
// 128 queued messages plus pending sends. The package desktop reserves
// one pending message per thread. Each message can hold the full FreeBSD
// 16 KiB maximum.
struct PosixMQ {
    private static let size = 16384
    private static let reservations = 128
    #if XFCE && PACKAGES
    private typealias Messages = InlineArray<576, Message?>
    private typealias Payload = InlineArray<9437184, UInt8>
    #elseif XFCE
    private typealias Messages = InlineArray<352, Message?>
    private typealias Payload = InlineArray<5767168, UInt8>
    #else
    private typealias Messages = InlineArray<224, Message?>
    private typealias Payload = InlineArray<3670016, UInt8>
    #endif

    // Single CPU, no queue access from interrupts, no recursive borrows.
    // Keep the zero-filled payload in BSS apart from metadata so even
    // initialization cannot require a kernel-stack copy of the pool.
    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var shared = PosixMQ()
    private nonisolated(unsafe) static var payload = Payload(repeating: 0)
    #else
    private static var shared = PosixMQ()
    private static var payload = Payload(repeating: 0)
    #endif

    static func access<T>(_ body: (inout PosixMQ) -> T) -> T {
        #if hasFeature(Embedded)
        unsafe body(&shared)
        #else
        body(&shared)
        #endif
    }

    private static func bytes(_ body: (inout Payload) -> Void) {
        #if hasFeature(Embedded)
        unsafe body(&payload)
        #else
        body(&payload)
        #endif
    }

    struct Notice {
        let pid: UInt64, fd: Int
        let tid: UInt64?, signal: UInt64, value: UInt64
    }

    enum Outcome {
        case done(ResultCode)
        case changed(ResultCode, Notice?)
        case sleep(UInt64)
    }

    private struct Queue {
        var name = InlineArray<255, UInt8>(repeating: 0)
        var length = 0
        var attributes: FilePermissions
        let start = FileTime.now ?? FileTime()
        let maximum: Int
        let size: Int
        var descriptions = 1
        var first: Int?
        var count = 0
        var receivers = 0
        var notice: Notice?

        func matches(_ path: Span<UInt8>) -> Bool {
            guard length > 0 && path.count == length else { return false }
            for i in 0..<length where path[i] != name[i] { return false }
            return true
        }

        mutating func notification() -> Notice? {
            guard let event = notice, count > 0, receivers == 0 else { return nil }
            notice = nil
            return event.signal == 0 ? nil : event
        }
    }

    private struct Message {
        let length: Int, priority: UInt64
        var next: Int?
    }
    private struct Wait {
        let tid: UInt64
        let index: Int, slot: Int
        let message: Int? // nil for a sleeping receiver
    }

    private var queues = InlineArray<100, Queue?>(repeating: nil)
    private var messages = Messages(repeating: nil)
    private var waiters = ThreadWaitSlots<Wait?>(repeating: nil)
    private var reserved = 0
    private(set) var revision: UInt64 = 0

    private static func word(_ data: Span<UInt8>, _ offset: Int) -> UInt64 {
        var n: UInt64 = 0
        for j in 0..<8 { n |= UInt64(data[offset + j]) << (8 * j) }
        return n
    }

    mutating func named(_ r: UserFrame, mask: UInt64, uid: UInt64, groups: GroupSet) -> ResultCode {
        let flags = r.x1 & 0xffff_ffff
        let unlink = r.x8 == 462
        let create = flags & 0x200 != 0
        if !unlink && (flags & 3 == 3 || flags & 0x40000 != 0) { return .error(22) }
        var maximum = 10, size = 1024
        if !unlink && create && r.x3 != 0 {
            guard let limits = UserSpace.read(r.x3, 64, { (Self.word($0, 8), Self.word($0, 16)) })
            else { return .error(14) }
            guard limits.0 > 0 && limits.0 <= 100, limits.1 > 0 && limits.1 <= Self.size
            else { return .error(22) }
            maximum = Int(limits.0)
            size = Int(limits.1)
        }
        return UserSpace.string(r.x0, limit: 256, tooLong: ResultCode.error(63)) { raw in
            guard raw.count >= 2 else { return .error(22) }
            let path = raw.extracting((raw[0] == 47 ? 1 : 0)..<raw.count)
            for j in 0..<path.count where path[j] == 47 { return .error(22) }
            if path[0] == 46 && (path.count == 1 || (path.count == 2 && path[1] == 46)) {
                return .error(22)
            }
            for i in 0..<queues.count where queues[i]?.matches(path) == true {
                if unlink {
                    guard uid == 0 || uid == queues[i]!.attributes.uid else { return .error(13) }
                    queues[i]!.length = 0
                    collect(i)
                    return .value(0)
                }
                if create && flags & 0x800 != 0 { return .error(17) }
                let requested: UInt64 = flags & 3 == 0 ? 4 : flags & 3 == 1 ? 2 : 6
                if let error = queues[i]!.attributes.access(requested, user: uid, groups: groups, directory: false) {
                    return .error(error)
                }
                queues[i]!.descriptions += 1
                return .value(UInt64(i))
            }
            guard !unlink && create else { return .error(2) }
            guard reserved + maximum <= Self.reservations else { return .error(23) }
            for i in 0..<queues.count where queues[i] == nil {
                let attrs = FilePermissions(uid: uid, gid: groups.effective, mode: r.x2 & ~mask & 0o6777)
                var q = Queue(length: path.count, attributes: attrs, maximum: maximum, size: size)
                for j in 0..<path.count { q.name[j] = path[j] }
                queues[i] = q
                reserved += maximum
                return .value(UInt64(i))
            }
            return .error(23)
        } ?? .error(14)
    }

    private mutating func collect(_ i: Int) {
        guard let q = queues[i], q.length == 0 && q.descriptions == 0 else { return }
        var current = q.first
        while let j = current {
            current = messages[j]?.next
            messages[j] = nil
        }
        reserved -= q.maximum
        queues[i] = nil
    }

    mutating func close(_ i: Int) {
        queues[i]!.descriptions -= 1
        collect(i)
    }

    mutating func permissions(_ i: Int) -> FilePermissions { queues.span[i]!.attributes }
    mutating func change(_ i: Int, _ r: UserFrame, uid: UInt64, groups: GroupSet) -> ResultCode {
        if r.x8 == 123 { return queues[i]!.attributes.chown(r.x1, r.x2, user: uid, groups: groups) }
        guard r.x8 == 124 else { return .error(45) }
        guard uid == 0 || uid == queues[i]!.attributes.uid else { return .error(1) }
        queues[i]!.attributes.mode = r.x1 & 0o777
        return .value(0)
    }

    mutating func stat(_ i: Int, _ address: UInt64) -> ResultCode {
        let q = queues.span[i]!
        return UserSpace.write(address, 224) { b in
            b.update(repeating: 0)
            b.put(24, 0o010000 | q.attributes.mode, width: 2)
            b.put(28, q.attributes.uid, width: 4)
            b.put(32, q.attributes.gid, width: 4)
            q.start.store(&b, at: 48)
            q.start.store(&b, at: 64)
            q.start.store(&b, at: 80)
            q.start.store(&b, at: 96)
        } ? .value(0) : .error(14)
    }

    mutating func attributes(_ i: Int, _ address: UInt64, flags: UInt32) -> ResultCode {
        guard address != 0 else { return .value(0) }
        let q = queues.span[i]!
        return UserSpace.write(address, 64) { b in
            b.update(repeating: 0)
            b.put(0, UInt64(flags & 4))
            b.put(8, UInt64(q.maximum))
            b.put(16, UInt64(q.size))
            b.put(24, UInt64(q.count))
        } ? .value(0) : .error(14)
    }

    mutating func readiness(_ i: Int, events: UInt16) -> UInt16 {
        let q = queues.span[i]!
        return events & ((q.count > 0 ? 0x41 : 0) | (q.count < q.maximum ? 4 : 0))
    }

    mutating func deregister(_ i: Int, pid: UInt64, fd: Int) {
        if let n = queues[i]?.notice, n.pid == pid && n.fd == fd { queues[i]?.notice = nil }
    }

    mutating func notify(_ i: Int, address: UInt64, pid: UInt64, fd: Int) -> Outcome {
        if address == 0 {
            deregister(i, pid: pid, fd: fd)
            return .done(.value(0))
        }
        guard let event = UserSpace.read(address, 80, { b in
            (Self.word(b, 0), Self.word(b, 8), Self.word(b, 16) & 0xffff_ffff)
        }) else { return .done(.error(14)) }
        let kind = event.0 & 0xffff_ffff
        let signal = kind == 0 ? 0 : event.0 >> 32
        guard kind == 0 || ((kind == 1 || kind == 4) && signal > 0 && signal <= 128)
        else { return .done(.error(22)) }
        guard queues[i]!.notice == nil else { return .done(.error(16)) }
        queues[i]!.notice = Notice(pid: pid, fd: fd, tid: kind == 4 ? event.2 : nil,
                                   signal: signal, value: event.1)
        if let notice = queues[i]!.notification() { return .changed(.value(0), notice) }
        return .done(.value(0))
    }

    private mutating func waiting(_ tid: UInt64) -> Int? {
        for j in 0..<waiters.count where waiters[j]?.tid == tid { return j }
        return nil
    }

    // A waiter pins the open file description separately from the fd.
    // Unlink, close and descriptor reuse cannot redirect a pending transfer.
    mutating func cancel(_ tid: UInt64) -> Int? {
        guard let j = waiting(tid), let w = waiters[j] else { return nil }
        if let m = w.message { messages[m] = nil }
        else { queues[w.index]!.receivers -= 1 }
        waiters[j] = nil
        return w.slot
    }

    mutating func retry(_ r: UserFrame, tid: UInt64, expired: Bool) -> (Outcome, Int?) {
        guard let j = waiting(tid), let w = waiters[j] else { return (.done(.error(9)), nil) }
        if ready(w) {
            if w.message == nil { queues[w.index]!.receivers -= 1 }
            waiters[j] = nil
            return (transfer(w, r), w.slot)
        }
        if expired { return (.done(.error(60)), cancel(tid)) }
        return (.sleep(revision), nil)
    }

    mutating func start(_ i: Int, slot: Int, flags: UInt32, tid: UInt64,
                        request r: UserFrame, timeoutError: UInt64?) -> Outcome {
        let send = r.x8 == 460
        var message: Int?
        if send {
            guard flags & 3 != 0 else { return .done(.error(9)) }
            let priority = r.x3 & 0xffff_ffff
            guard priority < 64 else { return .done(.error(22)) }
            guard r.x2 <= queues[i]!.size else { return .done(.error(40)) }
            for j in 0..<messages.count where messages[j] == nil { message = j; break }
            guard let j = message else { return .done(.error(12)) }
            if r.x2 > 0 {
                guard UserSpace.read(r.x1, r.x2, { input -> Void in
                    Self.bytes { data in
                        for k in 0..<input.count { data[j * Self.size + k] = input[k] }
                    }
                }) != nil else { return .done(.error(14)) }
            }
            messages[j] = Message(length: Int(r.x2), priority: priority)
        } else {
            guard flags & 3 != 1 else { return .done(.error(9)) }
            guard r.x2 >= queues[i]!.size else { return .done(.error(40)) }
        }
        let w = Wait(tid: tid, index: i, slot: slot, message: message)
        if ready(w) { return transfer(w, r) }
        if flags & 4 == 0 && timeoutError == nil {
            for j in 0..<waiters.count where waiters[j] == nil {
                waiters[j] = w
                if !send { queues[i]!.receivers += 1 }
                return .sleep(revision)
            }
        }
        if let j = message { messages[j] = nil }
        return .done(.error(flags & 4 != 0 ? 35 : timeoutError ?? 12))
    }

    private mutating func ready(_ w: Wait) -> Bool {
        let q = queues.span[w.index]!
        return w.message == nil ? q.count > 0 : q.count < q.maximum
    }

    private mutating func transfer(_ w: Wait, _ r: UserFrame) -> Outcome {
        revision &+= 1
        let i = w.index
        if let m = w.message {
            // Insert after every equal-priority message, preserving FIFO.
            var previous: Int?
            var current = queues[i]!.first
            while let j = current, messages[j]!.priority >= messages[m]!.priority {
                previous = j
                current = messages[j]!.next
            }
            messages[m]!.next = current
            if let previous { messages[previous]!.next = m }
            else { queues[i]!.first = m }
            queues[i]!.count += 1
            return .changed(.value(0), queues[i]!.notification())
        }

        // A fault copying a dequeued message to user space consumes it.
        guard let m = queues[i]!.first, let message = messages[m] else { return .done(.error(5)) }
        queues[i]!.first = message.next
        queues[i]!.count -= 1
        messages[m] = nil
        if message.length != 0 && !UserSpace.write(r.x1, UInt64(message.length), { output in
            Self.bytes { data in
                for k in 0..<output.count { output[k] = data[m * Self.size + k] }
            }
        }) { return .changed(.error(14), nil) }
        if r.x3 != 0 && !UserSpace.write(r.x3, 4, { $0.put(0, message.priority, width: 4) }) {
            return .changed(.error(14), nil)
        }
        return .changed(.value(UInt64(message.length)), nil)
    }
}
