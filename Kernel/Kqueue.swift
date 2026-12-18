// FreeBSD LP64 sys/event.h. Serialize each scan on the single CPU. A
// registration contains user values only, never a borrowed user pointer.
struct Kqueue {
    struct Wait {
        fileprivate var id: UInt64 = 0
        fileprivate var end: UInt64?
        var pollEnd: UInt64?
    }
    struct Status {
        var data: UInt64 = 0
        var eof = false
        var ready = false
        var revision: UInt64?
        var detachedWriter = false
        var vnode: Int?
    }
    enum ProcessState { case live, exited(UInt16), missing, restricted }
    typealias ProcessProbe = (UInt64) -> ProcessState
    private static let vnode: Int16 = -4, process: Int16 = -5, signal: Int16 = -6
    private static let exit: UInt32 = 0x8000_0000
    typealias Probe = (Int, Bool) -> Status?
    private static let read: Int16 = -1, write: Int16 = -2, timer: Int16 = -7, user: Int16 = -11
    private static let add: UInt16 = 1, delete: UInt16 = 2, enable: UInt16 = 4, disable: UInt16 = 8
    private static let once: UInt16 = 16, clear: UInt16 = 32, receipt: UInt16 = 64, dispatch: UInt16 = 128
    private static let trigger: UInt32 = 0x0100_0000

    private struct Event {
        var ident: UInt64
        var filter: Int16
        var flags: UInt16
        var options: UInt32
        var data: UInt64
        var token: UInt64

        static func load(_ address: UInt64) -> Self? {
            UserSpace.read(address, 64) { bytes in
                func word(_ index: Int) -> UInt64 {
                    var n: UInt64 = 0
                    for i in 0..<8 { n |= UInt64(bytes[index + i]) << (8 * i) }
                    return n
                }
                let fields = word(8)
                return Self(ident: word(0), filter: Int16(truncatingIfNeeded: fields),
                            flags: UInt16(truncatingIfNeeded: fields >> 16), options: UInt32(fields >> 32),
                            data: word(16), token: word(24))
            }
        }

        func store(_ address: UInt64) -> Bool {
            UserSpace.write(address, 64) { bytes in
                bytes.update(repeating: 0)
                bytes.put(0, ident)
                bytes.put(8, UInt64(UInt16(bitPattern: filter)), width: 2)
                bytes.put(10, UInt64(flags), width: 2)
                bytes.put(12, UInt64(options), width: 4)
                bytes.put(16, data)
                bytes.put(24, token)
            }
        }
    }
    private struct Note {
        var event: Event
        var enabled = true
        var triggered = false
        var interval: UInt64 = 0
        var due: UInt64?
        var reported: UInt64?
    }
    private var notes = InlineArray<64, Note?>(repeating: nil)
    private var cursor = 0
    // Ready on registration precedes later wakeups, even when EV_RECEIPT
    // returned only change acknowledgements in the registering call.
    private var activated: UInt64 = 0
    private var vnodeNotes: UInt64 = 0
    private var id: UInt64 = 0
    private var owner: UInt64 = 0

    // Shared by duplicate file descriptions. Ordinary kqueues are not
    // inherited across fork. Nested kqueues are rejected before probing.
    private struct Bank {
        var queues = InlineArray<32, Kqueue>(repeating: Kqueue())
        var serial: UInt64 = 0
        var signalWake = false
    }
    #if hasFeature(Embedded)
    nonisolated(unsafe) private static var bank = Bank()
    #else
    private static var bank = Bank()
    #endif
    private static func access<T>(_ body: (inout Bank) -> T) -> T {
        #if hasFeature(Embedded)
        unsafe body(&bank)
        #else
        body(&bank)
        #endif
    }
    static func allocate() -> Int? {
        access { pool in
            for i in 0..<pool.queues.count where pool.queues[i].id == 0 {
                guard pool.serial < .max else { return nil }
                pool.serial += 1
                pool.queues[i].id = pool.serial
                return i
            }
            return nil
        }
    }
    static func release(_ index: Int) {
        access { $0.queues[index] = Kqueue() }
    }
    static func detach(_ index: Int, fd: Int) {
        access { pool in
            for i in 0..<pool.queues[index].notes.count {
                guard let event = pool.queues[index].notes[i]?.event,
                      event.ident == fd,
                      event.filter == read || event.filter == write || event.filter == vnode else { continue }
                pool.queues[index].notes[i] = nil
                pool.queues[index].vnodeNotes &= ~(1 << i)
                pool.queues[index].activated &= ~(1 << i)
            }
        }
    }
    // An open descriptor pins its inode. Latch NOTE_DELETE before a
    // hard link disappears, even if another name still points at it.
    static func deleted(_ inode: Int) -> Bool {
        access { pool in
            var wake = false
            for i in 0..<pool.queues.count {
                var bits = pool.queues[i].vnodeNotes
                while bits != 0 {
                    let slot = bits.trailingZeroBitCount
                    bits &= bits - 1
                    if pool.queues[i].notes[slot]?.event.data == UInt64(inode) {
                        pool.queues[i].notes[slot]?.triggered = true
                        wake = true
                    }
                }
            }
            return wake
        }
    }

    // Count notifications when posted, even if the signal is ignored,
    // blocked, or already pending. The owning process loses all kqueue
    // descriptors on exit, before the scheduler can reuse its PID.
    static func postSignal(_ number: UInt64, to pid: UInt64) {
        guard pid != 0 && number != 0 else { return }
        access { pool in
            for i in 0..<pool.queues.count where pool.queues[i].owner == pid {
                if pool.queues[i].recordSignal(number) { pool.signalWake = true }
            }
        }
    }

    private mutating func recordSignal(_ number: UInt64) -> Bool {
        for i in 0..<notes.count {
            guard let note = notes[i], note.event.filter == Self.signal, note.event.ident == number else { continue }
            notes[i]?.event.data = min(note.event.data + 1, UInt64(Int64.max))
            return note.enabled
        }
        return false
    }

    static func takeSignalWake() -> Bool {
        access { pool in
            guard pool.signalWake else { return false }
            pool.signalWake = false
            return true
        }
    }

    // Latch the wait status while the PID still denotes this process.
    // Reaping and reuse of that slot cannot replace a pending event.
    static func exited(_ pid: UInt64, _ status: UInt16) {
        access { pool in
            for i in 0..<pool.queues.count where pool.queues[i].id != 0 {
                pool.queues[i].recordExit(pid, status)
            }
        }
    }

    private mutating func recordExit(_ pid: UInt64, _ status: UInt16) {
        for i in 0..<notes.count {
            guard let note = notes[i], !note.triggered, note.event.filter == Self.process,
                  note.event.ident == pid else { continue }
            notes[i]?.event.data = UInt64(status)
            notes[i]?.triggered = true
        }
    }

    static func readable(_ index: Int, now: UInt64, next: inout UInt64?, probe: Probe) -> Bool {
        access { pool in pool.queues[index].hasEvent(now, &next, probe) }
    }
    private func hasEvent(_ now: UInt64, _ next: inout UInt64?, _ probe: Probe) -> Bool {
        for i in 0..<notes.count {
            guard var note = notes[i], note.enabled else { continue }
            if Self.sample(&note, now, probe) != nil { return true }
            if let due = note.due { next = min(next ?? due, due) }
        }
        return false
    }

    // Round up to the next hardware tick. Refuse unrepresentable intervals.
    private static func ticks(_ value: UInt64, units: UInt64, hz: UInt64) -> UInt64? {
        guard value <= Int64.max, (1000...16_000_000_000).contains(hz) else { return nil }
        let fraction = ((value % units) * hz + units - 1) / units
        guard value / units <= (UInt64.max - fraction) / hz else { return nil }
        return (value / units) * hz + fraction
    }

    private mutating func change(_ event: Event, _ now: UInt64, _ hz: UInt64,
                                 _ target: ProcessProbe, _ probe: Probe) -> UInt64 {
        let flags = event.flags
        guard flags & ~0x2ff == 0, flags & 3 != 3, flags & 12 != 12 else { return 22 }
        var match: Int?, empty: Int?
        for i in 0..<notes.count {
            guard let existing = notes[i]?.event else {
                if empty == nil { empty = i }
                continue
            }
            if existing.ident == event.ident && existing.filter == event.filter { match = i; break }
        }
        if flags & Self.delete != 0 {
            guard let match else { return 2 }
            notes[match] = nil
            vnodeNotes &= ~(1 << match)
            activated &= ~(1 << match)
            return 0
        }
        let adding = flags & Self.add != 0
        guard adding || match != nil else { return 2 }
        guard let slot = match ?? empty else { return 12 }
        var note = notes[slot] ?? Note(event: event)
        if adding {
            guard flags & 0x200 == 0 else { return 22 }
            note = Note(event: event)
            note.event.flags &= Self.once | Self.clear | Self.dispatch | Self.receipt
            switch event.filter {
            case Self.read, Self.write:
                guard event.ident < 0x8000_0000, let status = probe(Int(event.ident), event.filter == Self.write)
                else { return 9 }
                guard event.options == 0, flags & Self.clear == 0 || status.revision != nil else { return 45 }
                if status.detachedWriter { return 32 } // EPIPE on a new write filter
                if status.ready || status.eof { activated |= 1 << slot }
                else { activated &= ~(1 << slot) }
            case Self.vnode:
                guard event.ident < 0x8000_0000, let status = probe(Int(event.ident), false)
                else { return 9 }
                guard event.options == 1, let inode = status.vnode else { return 45 } // NOTE_DELETE
                note.event.data = UInt64(inode)
                vnodeNotes |= 1 << slot
            case Self.signal:
                note.event.flags = (note.event.flags & ~Self.add) | Self.clear
                note.event.data = notes[slot]?.event.data ?? 0
                note.event.options = 0
            case Self.process:
                guard event.options == Self.exit else { return 45 }
                note.event.flags |= Self.clear
                switch target(event.ident) {
                case .missing: return 3
                case .restricted: return 94
                case .live: break
                case .exited(let status):
                    note.event.data = UInt64(status)
                    note.triggered = true
                }
            case Self.timer:
                let units: UInt64
                switch event.options {
                case 0, 2: units = 1000
                case 1: units = 1
                case 4: units = 1_000_000
                case 8: units = 1_000_000_000
                default: return 22
                }
                guard let interval = Self.ticks(event.data, units: units, hz: hz),
                      interval <= .max - now else { return 22 }
                note.interval = max(1, interval)
                note.due = now + interval
                note.event.flags |= Self.clear
            case Self.user:
                note.event.options &= 0x00ff_ffff
            default: return 22
            }
        }
        if flags & 0x200 == 0 { note.event.token = event.token }
        if flags & Self.enable != 0 { note.enabled = true }
        if flags & Self.disable != 0 { note.enabled = false }
        if event.filter == Self.user {
            note.event.data = event.data
            let bits = event.options & 0x00ff_ffff
            switch event.options >> 30 {
            case 1: note.event.options &= bits
            case 2: note.event.options |= bits
            case 3: note.event.options = bits
            default: break
            }
            if event.options & Self.trigger != 0 { note.triggered = true }
        }
        notes[slot] = note
        return 0
    }

    private static func sample(_ note: inout Note, _ now: UInt64, _ probe: Probe) -> Event? {
        var event = note.event
        switch event.filter {
        case read, write:
            guard let status = probe(Int(event.ident), event.filter == write) else { return nil }
            guard status.ready || status.eof else { return nil }
            if event.flags & clear != 0 {
                if note.reported == status.revision { return nil }
                note.reported = status.revision
            }
            if status.eof { event.flags |= 0x8000 }
            if status.detachedWriter { event.flags |= once }
            event.data = status.data
        case vnode:
            guard note.triggered else { return nil }
            event.data = 0
            if event.flags & clear != 0 { note.triggered = false }
        case signal:
            guard event.data != 0 else { return nil }
            note.event.data = 0
        case process:
            guard note.triggered else { return nil }
            event.flags |= 0x8000 | once // EV_EOF and EV_ONESHOT
        case timer:
            guard let due = note.due, now >= due else { return nil }
            let elapsed = now - due
            let count = elapsed / note.interval
            event.data = event.flags & once != 0 ? 1 : min(count, UInt64(Int64.max) - 1) + 1
            let delta = note.interval - (elapsed % note.interval)
            note.due = delta <= .max - now ? now + delta : nil
        case user:
            guard note.triggered else { return nil }
            if event.flags & clear != 0 { note.triggered = false }
        default: return nil
        }
        if event.flags & dispatch != 0 { note.enabled = false }
        return event
    }

    static func call(_ index: Int, _ r: UserFrame, wait: inout Wait, wakeAt: inout UInt64?,
                     retry: Bool, now: UInt64, hz: UInt64, owner: UInt64, target: ProcessProbe, probe: Probe) -> ResultCode? {
        access { pool in
            pool.queues[index].owner = owner
            return pool.queues[index].scan(r, wait: &wait, wakeAt: &wakeAt, retry: retry,
                                   now: now, hz: hz, target: target, probe: probe)
        }
    }

    private mutating func scan(_ r: UserFrame, wait: inout Wait, wakeAt: inout UInt64?,
                               retry: Bool, now: UInt64, hz: UInt64, target: ProcessProbe, probe: Probe) -> ResultCode? {
        let changes = r.x2 & 0xffff_ffff, outputs = r.x4 & 0xffff_ffff
        guard changes <= 1024, outputs <= 0x7fff_ffff else { return .error(22) }
        guard r.x1 <= .max - changes * 64, r.x3 <= .max - min(outputs, 1024) * 64 else { return .error(14) }
        var n: UInt64 = 0
        if retry {
            guard wait.id == id else { return .error(9) }
        } else {
            wait = Wait(id: id)
            if r.x5 != 0 {
                guard let (sec, ns) = UserSpace.read(r.x5, 16, { bytes in
                    var s: UInt64 = 0, ns: UInt64 = 0
                    for j in 0..<8 {
                        s |= UInt64(bytes[j]) << (8 * j)
                        ns |= UInt64(bytes[j + 8]) << (8 * j)
                    }
                    return (s, ns)
                }) else { return .error(14) }
                guard ns < 1_000_000_000, let a = Self.ticks(sec, units: 1, hz: hz),
                      let b = Self.ticks(ns, units: 1_000_000_000, hz: hz),
                      a <= .max - now, b <= .max - now - a else { return .error(22) }
                wait.end = now + a + b
            }
            for i in 0..<changes {
                guard var event = Event.load(r.x1 + i * 64) else { return .error(14) }
                let error = change(event, now, hz, target, probe)
                if error == 0 && event.flags & Self.receipt == 0 { continue }
                guard n < outputs else { return .error(error == 0 ? 22 : error) }
                event.flags = 0x4000
                event.data = error
                guard event.store(r.x3 + n * 64) else { return .error(14) }
                n += 1
            }
            if n > 0 || outputs == 0 { return .value(n) }
        }
        wakeAt = wait.end
        let first = cursor
        let initial = activated
        var offset = 0
        while activated != 0 || offset < notes.count {
            let i: Int
            if activated != 0 {
                i = activated.trailingZeroBitCount
                activated &= activated - 1
            } else {
                i = (first + offset) % notes.count
                offset += 1
                if initial & (1 << i) != 0 { continue }
            }
            guard var note = notes[i], note.enabled else { continue }
            if let event = Self.sample(&note, now, probe) {
                guard event.store(r.x3 + n * 64) else { return .error(14) }
                if event.flags & Self.once != 0 { vnodeNotes &= ~(1 << i) }
                notes[i] = event.flags & Self.once == 0 ? note : nil
                n += 1
                cursor = (i + 1) % notes.count
                if n == outputs { break }
            } else if let due = note.due {
                wakeAt = min(wakeAt ?? due, due)
            }
        }
        if n > 0 || (wait.end ?? .max) <= now { return .value(n) }
        return nil
    }
}
