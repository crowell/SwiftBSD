// FreeBSD pts(4). Shared terminal state lives as long as an endpoint's
// open description. Descriptor aliases and fork use Filesystem's refcounts.
struct Pseudoterminal {
    struct Handle: Equatable {
        let index: Int
        let generation: UInt64
    }

    private struct Buffer {
        private var bytes = InlineArray<8192, UInt8>(repeating: 0)
        private var head = 0
        private(set) var count = 0
        var free: Int { bytes.count - count }
        var revision: UInt64 = 0

        mutating func push(_ byte: UInt8) {
            precondition(free > 0)
            bytes[(head + count) % bytes.count] = byte
            count += 1
            revision &+= 1
        }
        mutating func truncate(_ size: Int) {
            precondition(size >= 0 && size <= count)
            count = size
        }
        func peek(_ index: Int) -> UInt8 { bytes[(head + index) % bytes.count] }
        mutating func take(_ address: UInt64, _ size: Int, packet: Bool) -> Bool {
            let prefix = packet ? 1 : 0
            guard UserSpace.write(address, UInt64(size + prefix), { data in
                if packet { data[0] = 0 }
                for i in 0..<size { data[i + prefix] = peek(i) }
            }) else { return false }
            head = (head + size) % bytes.count
            count -= size
            return true
        }
    }

    // Single-CPU ownership. No scheduler operation or interrupt can switch
    // processes while a pair is borrowed, including during checked copyout.
    private struct Pool {
        var pairs = InlineArray<8, Pseudoterminal>(repeating: Pseudoterminal())
        var generation: UInt64 = 0
        var pending: UInt8 = 0
    }
    #if hasFeature(Embedded)
    nonisolated(unsafe) private static var pool = Pool()
    #else
    private static var pool = Pool()
    #endif
    private static func access<T>(_ body: (inout Pool) -> T) -> T {
        #if hasFeature(Embedded)
        unsafe body(&pool)
        #else
        body(&pool)
        #endif
    }
    static func withPair<T>(_ i: Int, _ body: (inout Self) -> T) -> T {
        access { pool in
            let result = body(&pool.pairs[i])
            if pool.pairs[i].signals != 0 { pool.pending |= 1 << i }
            return result
        }
    }

    // Queue signals while the open file is borrowed, then deliver after
    // releasing the file and terminal tables. One bitmap per pair coalesces
    // repeated standard signals. No scheduler callback can re-enter a borrow.
    struct Event {
        let terminal: Handle
        let group: UInt64
        let signal: UInt64
    }

    static func nextEvent() -> Event? {
        access { pool in
            while pool.pending != 0 {
                let i = pool.pending.trailingZeroBitCount
                guard let group = pool.pairs[i].foreground, pool.pairs[i].signals != 0 else {
                    pool.pending &= ~(1 << i)
                    pool.pairs[i].signals = 0
                    continue
                }
                let number = pool.pairs[i].signals.trailingZeroBitCount
                pool.pairs[i].signals &= ~(1 << number)
                if pool.pairs[i].signals == 0 { pool.pending &= ~(1 << i) }
                let handle = Handle(index: i, generation: pool.pairs[i].generation)
                return Event(terminal: handle, group: group, signal: UInt64(number))
            }
            return nil
        }
    }

    private var signals: UInt32 = 0
    private var masterOpen = false
    private var slaveOpens = 0
    private var hadSlave = false
    private var packet = false
    private var generation: UInt64 = 0
    private(set) var uid: UInt64 = 0
    private var session: UInt64?
    private(set) var foreground: UInt64?
    private var input = Buffer()
    private var output = Buffer()
    private var complete = 0
    private var eofPending = false
    private var iflag: UInt64 = 0x100
    private var oflag: UInt64 = 3
    private var cflag: UInt64 = 0x4b00
    private var lflag: UInt64 = 0x58b
    private var control: InlineArray<20, UInt8> = [
        4, 255, 255, 127, 23, 21, 18, 8, 3, 28, 26, 25, 17, 19, 22, 15, 1, 0, 20, 255
    ]
    private var speeds: UInt64 = (9600 << 32) | 9600
    private var winsize: UInt64 = (80 << 16) | 24
    private var canonical: Bool { lflag & 0x100 != 0 }

    static func allocate(uid: UInt64) -> Int? {
        access { pool in
            for i in 0..<pool.pairs.count where !pool.pairs[i].masterOpen && pool.pairs[i].slaveOpens == 0 {
                guard pool.generation < .max else { return nil }
                pool.generation += 1
                pool.pairs[i] = Pseudoterminal()
                pool.pairs[i].masterOpen = true
                pool.pairs[i].uid = uid
                pool.pairs[i].generation = pool.generation
                return i
            }
            return nil
        }
    }
    static func visible(_ i: Int) -> Bool { withPair(i) { $0.masterOpen } }
    static func active(_ handle: Handle) -> Bool {
        withPair(handle.index) { $0.masterOpen && $0.generation == handle.generation }
    }

    // Invalidate all slave opens and old controlling-terminal handles.
    // The master remains open and can acquire a new slave at the same path.
    static func revoke(_ index: Int) -> Bool {
        access { pool in
            guard pool.generation < .max else { return false }
            pool.generation += 1
            pool.pending &= ~(1 << index)
            pool.pairs[index].generation = pool.generation
            pool.pairs[index].signals = 0
            pool.pairs[index].session = nil
            pool.pairs[index].foreground = nil
            pool.pairs[index].slaveOpens = 0
            pool.pairs[index].input.truncate(0)
            pool.pairs[index].output.truncate(0)
            pool.pairs[index].input.revision &+= 1
            pool.pairs[index].output.revision &+= 1
            pool.pairs[index].complete = 0
            pool.pairs[index].eofPending = false
            return true
        }
    }

    mutating func openSlave() -> Bool {
        guard masterOpen else { return false }
        hadSlave = true
        slaveOpens += 1
        return true
    }
    mutating func close(master: Bool) {
        if master {
            if foreground != nil { signals |= 1 << 1 } // SIGHUP on the last master close
            masterOpen = false
            complete = input.count
            input.revision &+= 1
        } else {
            precondition(slaveOpens > 0)
            slaveOpens -= 1
            if slaveOpens == 0 {
                // FreeBSD flushes unread slave output before the master
                // sees EOF. Other live slave opens still own the queue.
                output.truncate(0)
                output.revision &+= 1
            }
        }
    }
    private func hungUp(_ master: Bool) -> Bool { master ? hadSlave && slaveOpens == 0 : !masterOpen }
    private func available(_ master: Bool) -> Int { master ? output.count : complete }
    func status(master: Bool, writing: Bool) -> Kqueue.Status {
        let eof = hungUp(master)
        if writing {
            let space = master ? input.free : output.free
            return Kqueue.Status(data: UInt64(space), eof: eof, ready: space >= 2,
                                 revision: master ? input.revision : output.revision)
        }
        let n = available(master)
        return Kqueue.Status(data: UInt64(n), eof: eof, ready: n > 0 || (!master && eofPending),
                             revision: master ? output.revision : input.revision)
    }

    func poll(master: Bool, events: UInt16) -> UInt16 {
        let r = status(master: master, writing: false)
        var bits: UInt16 = r.ready || r.eof ? events & 0x41 : 0
        if r.eof { bits |= 0x10 }
        else if status(master: master, writing: true).ready { bits |= events & 4 }
        return bits
    }

    mutating func read(master: Bool, address: UInt64, length: UInt64) -> ResultCode {
        var end = false
        return read(master: master, address: address, length: length, offset: 0, end: &end)
    }

    // One readv is one terminal read. Even when the boundary falls between
    // vectors, include TIOCPKT once and consume at most one canonical line.
    mutating func read(master: Bool, address: UInt64, length: UInt64,
                       offset: Int, end: inout Bool) -> ResultCode {
        if length == 0 { return .value(0) }
        guard length <= Int.max else { return .error(22) }
        var size = min(Int(length), available(master))
        if size == 0 {
            if !master && eofPending { eofPending = false; return .value(0) }
            return hungUp(master) || (!master && !canonical && control[16] == 0 && control[17] == 0)
                ? .value(0) : .error(35)
        }
        if master {
            let prefix = packet && offset == 0
            if prefix { size = min(size, Int(length) - 1) }
            guard output.take(address, size, packet: prefix) else { return .error(14) }
            return .value(UInt64(size) + (prefix ? 1 : 0))
        }
        if canonical {
            for i in 0..<size where endOfLine(input.peek(i)) {
                size = i + 1
                end = true
                break
            }
        }
        guard input.take(address, size, packet: false) else { return .error(14) }
        complete -= size
        return .value(UInt64(size))
    }

    private func matches(_ ch: UInt8, _ i: Int) -> Bool { ch != 255 && ch == control[i] }
    private func endOfLine(_ ch: UInt8) -> Bool { ch == 10 || matches(ch, 1) || matches(ch, 2) }
    private mutating func emit(_ ch: UInt8) -> Bool {
        let cr = oflag & 3 == 3 && ch == 10
        guard output.free >= (cr ? 2 : 1) else { return false }
        if cr { output.push(13) }
        output.push(ch)
        return true
    }

    private mutating func key(_ byte: UInt8) -> Bool {
        var ch = iflag & 0x20 == 0 ? byte : byte & 0x7f
        if ch == 13 {
            if iflag & 0x80 != 0 { return true }
            if iflag & 0x100 != 0 { ch = 10 }
        } else if ch == 10 && iflag & 0x40 != 0 { ch = 13 }
        let echo = lflag & 8 != 0
        if lflag & 0x80 != 0 && (matches(ch, 8) || matches(ch, 9) || matches(ch, 10)) {
            let signal = matches(ch, 8) ? 2 : (matches(ch, 9) ? 3 : 18)
            if foreground != nil { signals |= 1 << signal }
            if lflag & 0x8000_0000 == 0 {
                input.truncate(0)
                complete = 0
                eofPending = false
                if signal != 18 { output.truncate(0) }
            }
            if echo {
                if lflag & 0x40 != 0 && ch < 32 && output.free >= 2 {
                    output.push(94)
                    output.push(ch + 64)
                } else { _ = emit(ch) }
            }
            return true
        }
        if canonical && matches(ch, 0) {
            if complete == input.count { eofPending = true }
            complete = input.count
            input.revision &+= 1
            return true
        }
        if canonical && (matches(ch, 3) || matches(ch, 7) || matches(ch, 5)) {
            if input.count > complete {
                if echo && output.free < 3 { return false }
                input.truncate(matches(ch, 5) ? complete : input.count - 1)
                if echo { output.push(8); output.push(32); output.push(8) }
            }
            return true
        }
        let end = !canonical || endOfLine(ch)
        guard input.free > 0 else { return false }
        if !end && input.free == 1 { return true } // reserve a newline
        if (echo || (ch == 10 && lflag & 0x10 != 0)) && !emit(ch) { return false }
        input.push(ch)
        if end { complete = input.count }
        return true
    }
    mutating func write(master: Bool, address: UInt64, length: UInt64) -> ResultCode {
        if length == 0 { return .value(0) }
        if hungUp(master) { return .error(5) }
        guard length <= Int.max else { return .error(22) }
        return UserSpace.read(address, min(length, 8192)) { bytes -> ResultCode in
            var n = 0
            while n < bytes.count && (master ? key(bytes[n]) : emit(bytes[n])) { n += 1 }
            return n == 0 ? .error(35) : .value(UInt64(n))
        } ?? .error(14)
    }

    mutating func ioctl(_ cmd: UInt64, _ address: UInt64, master: Bool, index: Int,
                        owner: UInt64?, controlling: inout Handle?) -> ResultCode {
        func value(_ n: UInt64, _ size: Int = 4) -> ResultCode {
            UserSpace.write(address, UInt64(size)) { $0.put(0, n, width: size) } ? .value(0) : .error(14)
        }
        func word(_ data: Span<UInt8>, _ offset: Int, _ size: Int = 4) -> UInt64 {
            var n: UInt64 = 0
            for i in 0..<size { n |= UInt64(data[offset + i]) << (8 * i) }
            return n
        }
        switch cmd {
        case 0x2000_741c: return master ? .value(0) : .error(25) // TIOCPTMASTER
        case 0x4004_740f: return value(UInt64(index))
        case 0x4004_667a: return value(4) // FIODTYPE
        case 0x4004_667f: return value(UInt64(available(master)))
        case 0x8010_6678: // FIODGNAME
            guard let (length, ptr) = UserSpace.read(address, 16, { (word($0, 0), word($0, 8, 8)) })
            else { return .error(14) }
            guard length >= 6 && length <= Int32.max else { return .error(22) }
            return UserSpace.write(ptr, 6) { bytes in
                bytes[0] = 112; bytes[1] = 116; bytes[2] = 115; bytes[3] = 47
                bytes[4] = 48 + UInt8(index); bytes[5] = 0
            } ? .value(0) : .error(14)
        case 0x2000_7461: // TIOCSCTTY
            guard !master, let owner, session == nil || session == owner else { return .error(1) }
            session = owner
            foreground = owner
            controlling = Handle(index: index, generation: generation)
            return .value(0)
        case 0x4004_7463, 0x4004_7477:
            guard let id = cmd == 0x4004_7463 ? session : foreground else { return .error(25) }
            return value(id)
        case 0x8004_7476:
            guard let owner, owner == session else { return .error(25) }
            guard let group = UserSpace.read(address, 4, { word($0, 0) }) else { return .error(14) }
            guard group > 0 && group <= Int32.max else { return .error(22) }
            foreground = group
            return .value(0)
        case 0x4004_741a: return value(0) // TIOCGETD, TTYDISC
        case 0x4008_7468: return value(winsize, 8)
        case 0x8008_7467:
            guard let size = UserSpace.read(address, 8, { word($0, 0, 8) }) else { return .error(14) }
            if size != winsize && foreground != nil { signals |= 1 << 28 } // SIGWINCH
            winsize = size
            return .value(0)
        case 0x8004_7470 where master:
            guard let mode = UserSpace.read(address, 4, { word($0, 0) }) else { return .error(14) }
            packet = mode != 0
            return .value(0)
        case 0x402c_7413:
            return UserSpace.write(address, 44) { bytes in
                bytes.put(0, iflag, width: 4)
                bytes.put(4, oflag, width: 4)
                bytes.put(8, cflag, width: 4)
                bytes.put(12, lflag, width: 4)
                for i in 0..<20 { bytes[16 + i] = control[i] }
                bytes.put(36, speeds)
            } ? .value(0) : .error(14)
        case 0x802c_7414, 0x802c_7415, 0x802c_7416:
            return UserSpace.read(address, 44) { bytes -> ResultCode in
                if cmd == 0x802c_7416 { input.truncate(0); complete = 0; eofPending = false }
                iflag = word(bytes, 0)
                oflag = word(bytes, 4)
                cflag = word(bytes, 8)
                lflag = word(bytes, 12)
                for i in 0..<20 { control[i] = bytes[i + 16] }
                speeds = word(bytes, 36, 8)
                if !canonical { complete = input.count }
                return .value(0)
            } ?? .error(14)
        default: return .error(25)
        }
    }
}
