#if NETWORK && LOCAL_SOCKETS
// FreeBSD AF_LOCAL stream and datagram sockets. Filesystem resolves all paths before
// entering this table. A bind references its inode until the final close,
// so unlink+rebind cannot redirect a pending or established connection.
private extension Span where Element == UInt8 {
    var localWord: UInt64 {
        var value: UInt64 = 0
        for i in 0..<4 { value |= UInt64(self[i]) << (8 * i) }
        return value
    }
}

private extension MutableSpan where Element == UInt8 {
    mutating func storeLocal(_ offset: Int, _ value: UInt64) {
        for i in 0..<4 where offset + i < count { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

struct LocalAddress {
    private var bytes = InlineArray<104, UInt8>(repeating: 0)
    var length: Int { Int(size) }
    private var size: UInt64 = 16 // FreeBSD sun_noname is a zero-filled struct sockaddr
    private var count = 0

    mutating func load(_ address: UInt64, length: UInt64) -> UInt64? {
        guard length <= 255 else { return 63 } // SOCK_MAXADDRLEN
        guard length >= 2 else { return 22 }
        guard let family = UserSpace.read(address, length, { data in
            guard length <= 106 else { return data[1] }
            size = length
            count = 0
            while count < data.count - 2 && data[count + 2] != 0 {
                bytes[count] = data[count + 2]
                count += 1
            }
            return data[1]
        }) else { return 14 }
        guard family == 1 else { return 47 }
        return length > 2 && length <= 106 ? nil : 22
    }

    func path<T>(_ body: (Span<UInt8>) -> T) -> T {
        body(bytes.span.extracting(0..<count))
    }

    func store(_ address: UInt64, length: UInt64, fullSize: Bool = false) -> Bool {
        guard let capacity = UserSpace.read(length, 4, { $0.localWord }) else { return false }
        let n = min(capacity, size)
        if n != 0 && !UserSpace.write(address, n, { data in
            data[0] = UInt8(size)
            if data.count > 1 { data[1] = 1 }
            for i in 0..<max(0, data.count - 2) { data[i + 2] = bytes[i] }
        }) { return false }
        return UserSpace.write(length, 4) { $0.storeLocal(0, fullSize ? size : n) }
    }
}

// Credentials are snapshots taken by listen(2) and connect(2), independent
// of later setuid or descriptor inheritance. sys/sys/ucred.h LP64 xucred.
struct LocalPeer {
    let uid: UInt64
    let pid: UInt64
    private let group: UInt64
    private var supplementary = InlineArray<15, UInt32>(repeating: 0)
    private var count = 0

    private let realUID, realGID: UInt64

    init(uid: UInt64, pid: UInt64, groups: borrowing GroupSet, realUID: UInt64 = 0, realGID: UInt64 = 0) {
        self.realUID = realUID
        self.realGID = realGID
        self.uid = uid
        self.pid = pid
        self.group = groups.effective
        groups.withSupplementary { ids in
            count = min(supplementary.count, ids.count)
            for i in 0..<count { supplementary[i] = ids[i] }
        }
    }

    func message(_ data: inout MutableSpan<UInt8>) {
        data.update(repeating: 0)
        data.storeLocal(0, 100)
        data.storeLocal(4, 0xffff)
        data.storeLocal(8, 3)
        data.storeLocal(16, pid)
        data.storeLocal(20, realUID)
        data.storeLocal(24, uid)
        data.storeLocal(28, realGID)
        data.storeLocal(32, UInt64(count + 1))
        data.storeLocal(36, group)
        for i in 0..<count { data.storeLocal(40 + 4 * i, UInt64(supplementary[i])) }
    }

    func write(_ data: inout MutableSpan<UInt8>) {
        data.update(repeating: 0)
        data.storeLocal(4, uid)
        data.storeLocal(8, UInt64(count + 1))
        data.storeLocal(12, group)
        for i in 0..<count { data.storeLocal(16 + 4 * i, UInt64(supplementary[i])) }
        data.storeLocal(80, pid)
    }
}

// Each queued right owns one reference to an open file description.
// Numbers in the receiving process are chosen only during recvmsg.
struct LocalDescriptors {
    // File slots and descriptor numbers both fit UInt16. Keep grants
    // only for restricted descriptors, preserving the old limit of eight
    // explicit grants while allowing larger batches of ordinary files
    // without multiplying every stream's control-ring storage.
    static let capacity = 32
    private var values = InlineArray<32, UInt16>(repeating: 0)
    private var grants = InlineArray<8, Capability>(repeating: Capability())
    private var restricted: UInt32 = 0
    private(set) var count = 0
    var full: Bool { count == values.count }
    subscript(_ i: Int) -> Int { Int(values[i]) }

    func grant(_ i: Int) -> Capability {
        let bit = UInt32(1) << i
        guard restricted & bit != 0 else { return Capability() }
        return grants[(restricted & (bit - 1)).nonzeroBitCount]
    }

    mutating func append(_ value: Int, _ grant: Capability = Capability()) -> Bool {
        guard !full, let slot = UInt16(exactly: value) else { return false }
        if grant.restricted {
            let next = restricted.nonzeroBitCount
            guard next < grants.count else { return false }
            grants[next] = grant
            restricted |= UInt32(1) << count
        }
        values[count] = slot
        count += 1
        return true
    }
}

struct LocalMessage {
    var rights = LocalDescriptors()
    private var credentials: LocalPeer?
    private var rightsFirst = false
    var empty: Bool { rights.count == 0 && credentials == nil }

    // LP64 cmsghdr is 12 bytes with data aligned to 8. FreeBSD libnv
    // sends one adjacent SCM_RIGHTS record per descriptor. Coalesce
    // those records in order, with at most one SCM_CREDS before or after.
    mutating func load(_ io: NetworkIO, sender: LocalPeer,
                       resolve: (Int) -> (ResultCode, Capability)) -> UInt64? {
        // One CMSG_SPACE(sizeof(int)) per fd and an optional SCM_CREDS.
        guard io.controlLength <= 24 * LocalDescriptors.capacity + 104 else { return 40 } // EMSGSIZE
        guard io.controlLength >= 16 else { return 22 }
        let error = UserSpace.read(io.control, io.controlLength) { bytes -> UInt64 in
            var start = 0
            while start < bytes.count {
                guard bytes.count - start >= 16 else { return 22 }
                let record = bytes.extracting(start..<bytes.count)
                let length = Int(record.localWord)
                guard length >= 16, length <= record.count else { return 22 }
                guard record.extracting(4..<8).localWord == 0xffff else { return 22 }
                switch record.extracting(8..<12).localWord {
                case 1: // SCM_RIGHTS
                    guard length % 4 == 0 else { return 22 }
                    // unp_internalize ignores an empty rights array. Its data
                    // still crosses the stream without a control record.
                    if length == 16 { break }
                    if rights.count == 0 { rightsFirst = credentials == nil }
                    else if rightsFirst && credentials != nil { return 22 }
                    guard rights.count + (length - 16) / 4 <= LocalDescriptors.capacity else { return 40 }
                    var offset = 16
                    while offset < length {
                        let fd = Int(record.extracting(offset..<(offset + 4)).localWord)
                        let (result, grant) = resolve(fd)
                        switch result {
                        case .error(let e): return e
                        case .value(let slot):
                            guard rights.append(Int(slot), grant) else { return 40 }
                        }
                        offset += 4
                    }
                case 3: // SCM_CREDS always uses the sending process's identity.
                    guard credentials == nil, length == 100 else { return 22 }
                    credentials = sender
                default: return 45
                }
                start += (length + 7) & ~7
            }
            return 0
        } ?? 14
        return error == 0 ? nil : error
    }

    // FreeBSD copies whole control records. Never expose a partial right
    // or internal file slot. A peek can read credentials but must neither
    // install nor consume descriptors.
    func copyOut(_ io: NetworkIO, targets: LocalDescriptors,
                 deliver: inout Bool, eor: Bool = false) -> UInt64? {
        let capacity = io.control == 0 ? 0 : io.controlLength
        var used: UInt64 = 0
        var truncated = false
        for pass in 0..<2 {
            if (pass == 0) == rightsFirst {
                if rights.count == 0 { continue }
                let length = UInt64(16 + 4 * rights.count)
                let space = (length + 7) & ~7
                guard io.flags & 2 == 0, space <= capacity - used else { truncated = true; break }
                guard targets.count >= rights.count else { return 24 }
                guard io.control <= UInt64.max - used, UserSpace.write(io.control + used, space, { output in
                    output.update(repeating: 0)
                    output.storeLocal(0, length)
                    output.storeLocal(4, 0xffff)
                    output.storeLocal(8, 1)
                    for i in 0..<rights.count { output.storeLocal(16 + 4 * i, UInt64(targets[i])) }
                }) else { return 14 }
                deliver = true
                used += space
            } else if let credentials {
                guard capacity - used >= 104 else { truncated = true; break }
                guard io.control <= UInt64.max - used, UserSpace.write(io.control + used, 104, {
                    credentials.message(&$0)
                }) else { return 14 }
                used += 104
            }
        }
        guard UserSpace.write(io.header + 40, 8, {
            $0.storeLocal(0, used)
            $0.storeLocal(4, (truncated ? 0x20 : 0) | (eor ? 8 : 0))
        }) else { return 14 }
        return nil
    }
}

// Updated inside the socket table borrow, applied afterwards by Filesystem.
// The single CPU never schedules a process in between these two operations.
struct LocalTransfer {
    enum Effect { case none, retain, deliver, discard }
    var effect = Effect.none
    var message = LocalMessage()
    var targets = LocalDescriptors()
}

// Ancillary data accompanies the first byte of a successful sendmsg.
// Bound the metadata independently of the byte queue.
private struct LocalControls {
    private struct Record {
        var offset: Int
        let message: LocalMessage
    }
    private var records = InlineArray<8, Record?>(repeating: nil)
    private var count = 0

    var full: Bool { count == records.count }
    var empty: Bool { count == 0 }
    var first: LocalMessage? { records[0]?.offset == 0 ? records[0]?.message : nil }

    mutating func append(_ message: LocalMessage, at offset: Int) {
        records[count] = Record(offset: offset, message: message)
        count += 1
    }

    func limit(_ bytes: UInt64) -> UInt64 {
        guard let next = records[first == nil ? 0 : 1] else { return bytes }
        return min(bytes, UInt64(next.offset))
    }

    mutating func removeFirst() -> LocalDescriptors? {
        guard let record = records[0] else { return nil }
        count -= 1
        for i in 0..<count { records[i] = records[i + 1] }
        records[count] = nil
        return record.message.rights
    }

    mutating func consume(_ bytes: Int) {
        if count == 0 || bytes == 0 { return }
        if first != nil { _ = removeFirst() }
        for i in 0..<count { records[i]?.offset -= bytes }
    }
}

// The filesystem owns one entry per open description, plus a reservation
// for each queued connection. Paired stream bytes live in Pipes. No input
// from a network interface or an external address can reach this table.
struct LocalStreams {
    private struct Stream {
        var used = false
        var datagram = false
        var seqpacket = false
        var bindMode: UInt64 = 0o777
        var reuse: UInt64 = 0
        var bound: Int?
        var local = LocalAddress()
        var remote = LocalAddress()
        var controls = LocalControls()
        var peer: LocalPeer?
        var listener: LocalPeer?
        var endpoint: Int?
        var backlog = 0
        var pending = InlineArray<8, Int>(repeating: 0)
        var waiting = 0
        var noSignal = false
        var timeouts = Pipes.Timeouts()
        var sendLimit = UInt32(Pipes.socketCapacity)
        var receiveLimit = UInt32(Pipes.socketCapacity)
    }
    #if XFCE || NATIVE_DISK
    // The compiler materializes the initial control rings together.
    // Keep their initializer within the desktop stack-frame budget.
    typealias Slots<Element> = InlineArray<224, Element>
    #else
    typealias Slots<Element> = InlineArray<32, Element>
    #endif
    private var streams = Slots<Stream>(repeating: Stream())

    mutating func open(datagram: Bool = false, seqpacket: Bool = false) -> Int? {
        for i in 0..<streams.count where !streams[i].used {
            streams[i].used = true
            streams[i].datagram = datagram
            streams[i].seqpacket = seqpacket
            return i
        }
        return nil
    }

    mutating func pair(_ left: Int, _ right: Int, peer: LocalPeer) -> (Int, Int)? {
        guard let a = open() else { return nil }
        guard let b = open() else { streams[a].used = false; return nil }
        streams[a].endpoint = left
        streams[b].endpoint = right
        streams[a].peer = peer
        streams[b].peer = peer
        return (a, b)
    }

    // Each new edge goes to a connected socket with no outgoing edges.
    // This excludes cycles, including a self-reference, while allowing
    // the peer to send further rights before this socket is received.
    mutating func mayPass(_ socket: Int, over transport: Int) -> Bool {
        guard let source = streams[transport].endpoint, let target = streams[socket].endpoint else { return false }
        return socket != transport && target != (source ^ 1) && streams[socket].controls.empty
    }

    // Closing a listener also disposes of all unaccepted connections.
    mutating func discard(_ index: Int) -> LocalDescriptors? {
        if let rights = streams[index].controls.removeFirst() { return rights }
        for i in 0..<streams[index].waiting {
            let child = streams[index].pending[i]
            if let rights = streams[child].controls.removeFirst() { return rights }
        }
        return nil
    }

    mutating func close(_ index: Int) -> Int? {
        if streams[index].datagram { LocalDatagrams.access { $0.close(index) } }
        for i in 0..<streams[index].waiting {
            let child = streams[index].pending[i]
            if let endpoint = streams[child].endpoint { Pipes.release(endpoint) }
            streams[child] = Stream()
        }
        if let endpoint = streams[index].endpoint { Pipes.release(endpoint) }
        let inode = streams[index].bound
        streams[index] = Stream()
        return inode
    }

    // An inout borrow avoids materializing the entire InlineArray on
    // each lookup. These accessors only inspect a single stream.
    mutating func datagram(_ index: Int) -> Bool { streams.span[index].datagram }

    mutating func bindMode(_ index: Int) -> UInt64 { streams.span[index].bindMode }

    mutating func setBindMode(_ index: Int, _ mode: UInt64) -> ResultCode {
        guard streams[index].bound == nil else { return .error(22) }
        streams[index].bindMode = mode & 0o777
        return .value(0)
    }

    mutating func canBind(_ index: Int) -> Bool { streams.span[index].bound == nil && streams.span[index].endpoint == nil }

    mutating func bind(_ index: Int, inode: Int, address: LocalAddress) {
        streams[index].bound = inode
        streams[index].local = address
    }

    mutating func listen(_ index: Int, backlog: Int32, credentials: LocalPeer) -> ResultCode {
        guard !streams[index].datagram else { return .error(45) }
        guard streams[index].bound != nil, streams[index].endpoint == nil else { return .error(22) }
        let limit = streams[index].pending.count
        streams[index].backlog = backlog < 0 ? limit : min(limit, max(1, Int(backlog)))
        streams[index].listener = credentials
        return .value(0)
    }

    mutating func disconnectDatagram(_ index: Int) {
        if streams[index].datagram { LocalDatagrams.access { $0.disconnect(index) } }
    }

    mutating func connectError(_ index: Int) -> UInt64? {
        if streams[index].listener != nil { return 45 }
        return streams[index].endpoint == nil ? nil : 56
    }

    mutating func connect(_ index: Int, inode: Int, credentials: LocalPeer) -> ResultCode {
        if let error = connectError(index) { return .error(error) }
        for i in 0..<streams.count where streams[i].bound == inode {
            let packet = streams[index].seqpacket
            guard streams[i].datagram == streams[index].datagram,
                  streams[i].seqpacket == packet else { return .error(41) }
            if streams[index].datagram {
                let name = streams[i].local
                streams[index].remote = name
                LocalDatagrams.access { $0.connect(index, to: i) }
                return .value(0)
            }
            let n = streams[i].waiting
            guard let server = streams[i].listener, n < streams[i].backlog else { return .error(61) }
            guard let child = open(seqpacket: packet) else { return .error(55) }
            guard let (clientEnd, serverEnd) = Pipes.allocate(socket: true, seqpacket: packet) else {
                streams[child].used = false
                return .error(55)
            }
            let local = streams[i].local, remote = streams[index].local
            streams[index].endpoint = clientEnd
            streams[index].remote = local
            streams[index].peer = server
            // solisten_clone snapshots SO_NOSIGPIPE when the child
            // enters the listen queue, before accept can change flags.
            let noSignal = streams[i].noSignal
            streams[child].noSignal = noSignal
            let timeouts = streams[i].timeouts
            streams[child].timeouts = timeouts
            let send = streams[i].sendLimit, receive = streams[i].receiveLimit
            streams[child].sendLimit = send
            streams[child].receiveLimit = receive
            Pipes.receiveLimit(serverEnd, UInt64(receive))
            Pipes.receiveLimit(clientEnd, UInt64(streams[index].receiveLimit))
            streams[child].endpoint = serverEnd
            streams[child].local = local
            streams[child].remote = remote
            streams[child].peer = credentials
            streams[i].pending[n] = child
            streams[i].waiting += 1
            return .value(0)
        }
        return .error(61)
    }

    mutating func accept(_ index: Int, address: UInt64, length: UInt64) -> ResultCode {
        guard streams[index].listener != nil else { return .error(22) }
        let n = streams[index].waiting
        guard n > 0 else { return .error(35) }
        let child = streams[index].pending[0]
        if address != 0 && !streams[child].remote.store(address, length: length, fullSize: true) {
            return .error(14)
        }
        for i in 1..<n {
            let next = streams[index].pending[i]
            streams[index].pending[i - 1] = next
        }
        streams[index].waiting -= 1
        return .value(UInt64(child))
    }

    mutating func datagramIO(_ index: Int, io: NetworkIO, receiving: Bool, to inode: Int? = nil) -> ResultCode {
        if receiving { return LocalDatagrams.access { $0.receive(index, io: io) } }
        var target: Int?
        if let inode {
            for i in 0..<streams.count where streams[i].bound == inode {
                guard streams[i].datagram else { return .error(41) }
                target = i
                break
            }
            guard target != nil else { return .error(61) }
        }
        let source = streams[index].local
        return LocalDatagrams.access { $0.send(index, to: target, source: source, io: io) }
    }

    // Poll reports POLLRDHUP only if requested. A read knote must
    // also carry EV_EOF and the exact remaining byte count on SHUT_WR.
    mutating func event(_ index: Int, writing: Bool) -> Kqueue.Status? {
        guard let endpoint = streams.span[index].endpoint else { return datagramEvent(index, writing: writing) }
        let status = Pipes.event(endpoint, writing: writing)
        return Kqueue.Status(data: status.data, eof: status.eof, ready: status.ready, revision: status.revision)
    }

    private mutating func datagramEvent(_ index: Int, writing: Bool) -> Kqueue.Status? {
        guard streams[index].datagram else { return nil }
        return LocalDatagrams.access { $0.status(index, writing: writing) }
    }

    mutating func poll(_ index: Int, _ events: UInt16) -> UInt16 {
        if let status = datagramEvent(index, writing: false) { return events & (status.ready ? 0x45 : 4) }
        if let endpoint = streams.span[index].endpoint { return Pipes.poll(endpoint, events) }
        return streams.span[index].waiting > 0 ? events & 0x41 : 0
    }

    mutating func count(_ index: Int) -> UInt64 {
        if let status = datagramEvent(index, writing: false) { return status.data }
        guard let endpoint = streams.span[index].endpoint else { return 0 }
        return Pipes.count(endpoint)
    }

    mutating func endpoint(_ index: Int) -> Int? { streams.span[index].endpoint }

    mutating func suppressesSignal(_ index: Int) -> Bool { streams.span[index].noSignal }

    mutating func timeouts(_ index: Int) -> Pipes.Timeouts { streams.span[index].timeouts }

    private mutating func option(_ index: Int, _ r: UserFrame) -> ResultCode {
        if Pipes.Timeouts.handles(r) { return streams[index].timeouts.option(r) }
        let level = r.x1 & 0xffff_ffff, option = r.x2 & 0xffff_ffff
        if r.x8 == 105 {
            guard level == 0xffff else { return .error(42) }
            guard r.x4 & 0xffff_ffff == 4 else { return .error(22) }
            guard let value = UserSpace.read(r.x3, 4, { $0.localWord }) else { return .error(14) }
            switch option {
            case 0x4, 0x200:
                // These flags never override the inode uniqueness check.
                if value != 0 { streams[index].reuse |= option }
                else { streams[index].reuse &= ~option }
            case 0x800: streams[index].noSignal = value != 0
            case 0x1001, 0x1002:
                if streams[index].datagram {
                    return LocalDatagrams.access { $0.setLimit(index, send: option == 0x1001, size: value) }
                }
                guard value > 0, value <= Int32.max else { return .error(22) }
                guard value <= Pipes.maxStreamBuffer else { return .error(55) }
                // FreeBSD local streams queue bytes on the receiver.
                // SO_SNDBUF is independent of the peer's high-water mark.
                if option == 0x1001 { streams[index].sendLimit = UInt32(value) }
                else {
                    streams[index].receiveLimit = UInt32(value)
                    if let endpoint = streams[index].endpoint { Pipes.receiveLimit(endpoint, value) }
                }
            default: return .error(42)
            }
            return .value(0)
        }
        let value: UInt64
        var credentials: LocalPeer?
        switch (level, option) {
        case (0xffff, 0x0002): value = streams[index].listener == nil ? 0 : option
        case (0xffff, 0x0800): value = streams[index].noSignal ? option : 0
        case (0xffff, 0x4), (0xffff, 0x200): value = streams[index].reuse & option
        case (0xffff, 0x1001), (0xffff, 0x1002):
            value = streams[index].datagram ? LocalDatagrams.access { $0.limit(index, send: option == 0x1001) }
                                            : UInt64(option == 0x1001 ? streams[index].sendLimit : streams[index].receiveLimit)
        case (0xffff, 0x1007): value = streams[index].datagram ? LocalDatagrams.access { $0.takeError(index) } : 0
        case (0xffff, 0x1008): value = streams[index].datagram ? 2 : streams[index].seqpacket ? 5 : 1
        case (0xffff, 0x1019): value = 1
        case (0xffff, 0x1016): value = 0
        case (0, 2), (0, 3): value = 0 // Automatic credential delivery disabled
        case (0, 1): // SOL_LOCAL, LOCAL_PEERCRED
            guard let peer = streams[index].peer else { return .error(57) }
            credentials = peer
            value = 0
        default: return .error(42)
        }
        guard let capacity = UserSpace.read(r.x4, 4, { $0.localWord }) else { return .error(14) }
        let n = min(capacity, credentials == nil ? 4 : 88)
        if n > 0 && !UserSpace.write(r.x3, n, { output in
            if let credentials { credentials.write(&output) }
            else { output.storeLocal(0, value) }
        }) { return .error(14) }
        return UserSpace.write(r.x4, 4) { $0.storeLocal(0, n) } ? .value(0) : .error(14)
    }

    mutating func call(_ index: Int, _ r: UserFrame) -> ResultCode {
        switch r.x8 {
        case 105, 118: return option(index, r)
        case 31, 32:
            if r.x8 == 31 {
                if let endpoint = streams[index].endpoint {
                    guard Pipes.socketInfo(endpoint)?.connected == true else { return .error(57) }
                } else {
                    guard streams[index].datagram, LocalDatagrams.access({ $0.connected(index) }) else { return .error(57) }
                }
            }
            let name = r.x8 == 31 ? streams[index].remote : streams[index].local
            return name.store(r.x1, length: r.x2, fullSize: true) ? .value(0) : .error(14)
        case 54:
            let bytes = count(index)
            return UserSpace.write(r.x2, 4) { $0.storeLocal(0, bytes) } ? .value(0) : .error(14)
        case 134:
            if streams[index].datagram {
                return LocalDatagrams.access { $0.shutdown(index, UInt32(truncatingIfNeeded: r.x1)) }
            }
            guard let endpoint = streams[index].endpoint else { return .error(57) }
            return Pipes.shutdown(endpoint, UInt32(truncatingIfNeeded: r.x1))
        default: return .error(45)
        }
    }

    mutating func transfer(_ index: Int, io: NetworkIO, receiving: Bool,
                           operation: inout LocalTransfer, waitAll: Bool = false) -> ResultCode {
        guard let endpoint = streams[index].endpoint else { return .error(57) }
        if !receiving {
            guard io.name == 0 else { return .error(56) }
            guard io.flags & ~(streams[index].seqpacket ? 0x20088 : 0x20080) == 0 else { return .error(45) }
            if operation.message.empty { return Pipes.send(endpoint, io) }
            guard io.size != 0 else { return .error(22) }
            let target = endpoint ^ 1
            for i in 0..<streams.count where streams[i].used && streams[i].endpoint == target {
                guard !streams[i].controls.full else { return .error(55) }
                let offset = Int(Pipes.count(target))
                let sent = Pipes.send(endpoint, io)
                if case .value(let n) = sent, n > 0 {
                    streams[i].controls.append(operation.message, at: offset)
                    operation.effect = .retain
                }
                return sent
            }
            return .error(32)
        }
        var allowed: UInt64 = io.header == 0 ? 0x82 : 0x440082
        if streams[index].seqpacket { allowed |= 0x50 }
        guard io.flags & ~allowed == 0 else { return .error(45) }
        if io.size == 0 { return .value(0) }
        let end = streams[index].seqpacket ? Pipes.recordEnd(endpoint) : nil
        let available = end.map { UInt64($0) } ?? Pipes.count(endpoint)
        let n = streams[index].controls.limit(min(io.size, available))
        if waitAll && streams[index].controls.empty && Pipes.waitForRecord(endpoint, bytes: io.size) {
            return .error(35)
        }
        if n == 0 && Pipes.poll(endpoint, 1) & 1 == 0 { return .error(35) }
        if io.name != 0 && !streams[index].remote.store(io.name, length: io.nameLength) { return .error(14) }
        var deliver = false
        if let first = streams[index].controls.first, n > 0 { operation.message = first }
        if io.header != 0 {
            if io.name == 0 && !UserSpace.write(io.header + 8, 4, { $0.update(repeating: 0) }) { return .error(14) }
            if let error = operation.message.copyOut(io, targets: operation.targets, deliver: &deliver,
                                                     eor: end == Int(n)) {
                // FreeBSD unp_externalize drops the failed control on EMFILE,
                // leaving its data readable. A copy fault can be retried.
                if error == 24 {
                    _ = streams[index].controls.removeFirst()
                    operation.effect = .discard
                }
                return .error(error)
            }
        }
        let result = Pipes.receive(endpoint, io, Int(n))
        if case .value(let size) = result, size > 0, io.flags & 2 == 0 {
            streams[index].controls.consume(Int(size))
            operation.effect = deliver ? .deliver : .discard
        }
        return result
    }
}

// FreeBSD uipc_sosend_dgram queues connected sends on the sender and
// sendto on the destination. These are independent high-water marks.
// Store messages in a shared bounded pool, separate from stream pipes.
private struct LocalDatagrams {
    private struct Queue {
        var first: Int?
        var last: Int?
        var charge = 0
        var count = 0
        var bytes = 0
        var priority: UInt64 = 0
    }

    private struct Socket {
        var target: Int?
        var outgoing = Queue()
        var direct = Queue()
        var peeked: Int?
        var bytes = 0
        var pending = 0
        var revision: UInt64 = 0
        var reset = false
        var shutRead = false
        var shutWrite = false
        var sendLimit = 16384
        var receiveLimit = 16384
    }

    // Only the first block carries a message header. All source names
    // are snapshots, never references to a sender or an inode.
    private struct Block {
        var next: Int?
        var continuation: Int?
        var source = LocalAddress()
        var length = 0
        var bytes = InlineArray<512, UInt8>(repeating: 0)
    }
    private var blocks = InlineArray<1024, Block>(repeating: Block())
    private var free: Int?
    private var allocated = 0
    private var sockets = LocalStreams.Slots<Socket>(repeating: Socket())
    private var serial: UInt64 = 0

    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var pool = LocalDatagrams()
    #else
    private static var pool = LocalDatagrams()
    #endif

    // The kernel is single-CPU. Never suspend or enter another syscall
    // while borrowing the pool or copying its contents to/from userspace.
    static func access<T>(_ body: (inout LocalDatagrams) -> T) -> T {
        #if hasFeature(Embedded)
        unsafe body(&pool)
        #else
        body(&pool)
        #endif
    }

    private mutating func allocate() -> Int? {
        if let slot = free {
            free = blocks[slot].next
            blocks[slot].next = nil
            blocks[slot].continuation = nil
            return slot
        }
        guard allocated < blocks.count else { return nil }
        allocated += 1
        return allocated - 1
    }

    private mutating func release(_ first: Int) {
        var current: Int? = first
        while let slot = current {
            current = blocks[slot].continuation
            blocks[slot].next = free
            free = slot
        }
    }

    private mutating func release(_ queue: Queue) {
        var current = queue.first
        while let slot = current {
            current = blocks[slot].next
            release(slot)
        }
    }

    private mutating func dequeue(_ queue: inout Queue) -> Int {
        let slot = queue.first!
        queue.first = blocks[slot].next
        if queue.first == nil { queue.last = nil }
        queue.count -= 1
        queue.bytes -= blocks[slot].length
        queue.charge -= blocks[slot].length + blocks[slot].source.length
        return slot
    }

    mutating func connected(_ index: Int) -> Bool { sockets.span[index].target != nil }

    mutating func connect(_ index: Int, to target: Int) {
        sockets[index].target = target
    }

    mutating func disconnect(_ index: Int) {
        guard let target = sockets[index].target else { return }
        sockets[index].target = nil
        let pending = sockets[index].outgoing
        sockets[index].outgoing = Queue()
        guard pending.count != 0 else { return }
        // Preserve unread datagrams on disconnect only if they cannot
        // crowd out unrelated sendto traffic (unp_disconnect).
        if !sockets[target].shutRead && sockets[target].direct.count == 0 {
            sockets[target].direct = pending
        } else {
            sockets[target].pending -= pending.count
            sockets[target].bytes -= pending.bytes
            release(pending)
        }
    }

    private mutating func flush(_ index: Int) {
        release(sockets[index].direct)
        sockets[index].direct = Queue()
        if let first = sockets[index].peeked { release(first) }
        sockets[index].peeked = nil
        for sender in 0..<sockets.count where sockets[sender].target == index {
            release(sockets[sender].outgoing)
            sockets[sender].outgoing = Queue()
        }
        sockets[index].pending = 0
        sockets[index].bytes = 0
    }

    mutating func close(_ index: Int) {
        flush(index)
        disconnect(index)
        for sender in 0..<sockets.count where sockets[sender].target == index {
            sockets[sender].target = nil
            sockets[sender].reset = true
            sockets[sender].revision &+= 1
        }
        sockets[index] = Socket()
    }

    mutating func shutdown(_ index: Int, _ how: UInt32) -> ResultCode {
        guard how <= 2 else { return .error(22) }
        if how != 1 {
            flush(index)
            sockets[index].shutRead = true
        }
        if how != 0 { sockets[index].shutWrite = true }
        return connected(index) ? .value(0) : .error(57)
    }

    mutating func takeError(_ index: Int) -> UInt64 {
        guard sockets[index].reset else { return 0 }
        sockets[index].reset = false
        return 54
    }

    mutating func limit(_ index: Int, send: Bool) -> UInt64 {
        UInt64(send ? sockets[index].sendLimit : sockets[index].receiveLimit)
    }

    mutating func setLimit(_ index: Int, send: Bool, size: UInt64) -> ResultCode {
        guard size > 0 else { return .error(22) }
        guard size <= 512 * 1024 else { return .error(55) }
        if send { sockets[index].sendLimit = Int(size) }
        else { sockets[index].receiveLimit = Int(size) }
        return .value(0)
    }

    mutating func status(_ index: Int, writing: Bool) -> Kqueue.Status {
        if writing { return Kqueue.Status(data: UInt64(sockets[index].sendLimit), eof: sockets[index].shutWrite, ready: true) }
        return Kqueue.Status(data: UInt64(sockets[index].bytes), eof: sockets[index].shutRead,
                             ready: sockets[index].pending > 0 || sockets[index].reset || sockets[index].shutRead,
                             revision: sockets[index].revision)
    }

    mutating func send(_ index: Int, to destination: Int?, source: LocalAddress, io: NetworkIO) -> ResultCode {
        guard io.flags & ~0x20088 == 0, io.controlLength == 0 else { return .error(45) }
        guard io.size <= 8192 else { return .error(40) }
        guard !sockets[index].shutWrite else { return .error(32) }
        if takeError(index) != 0 { return .error(54) }
        if destination != nil && connected(index) { return .error(56) }
        guard let target = destination ?? sockets[index].target else { return .error(39) }
        let direct = destination != nil
        if direct && sockets[target].shutRead { return .error(55) }
        var queue = direct ? sockets[target].direct : sockets[index].outgoing
        let capacity = direct ? sockets[target].receiveLimit : sockets[index].sendLimit
        let charge = Int(io.size) + source.length
        guard queue.charge + charge <= capacity, queue.count < capacity / 64,
              let first = allocate() else { return .error(55) }
        blocks[first].source = source
        blocks[first].length = Int(io.size)
        var slot = first
        var offset = 0
        for i in 0..<io.count {
            let vector = io.vectors[i]
            if vector.size == 0 { continue }
            let error = UserSpace.read(vector.address, vector.size) { input -> UInt64 in
                for j in 0..<input.count {
                    if offset == blocks[slot].bytes.count {
                        guard let next = allocate() else { return 55 }
                        blocks[slot].continuation = next
                        slot = next
                        offset = 0
                    }
                    blocks[slot].bytes[offset] = input[j]
                    offset += 1
                }
                return 0
            } ?? 14
            if error != 0 {
                release(first)
                return .error(error)
            }
        }
        // Publish once. Failed reads or allocations never expose a prefix.
        if let last = queue.last { blocks[last].next = first }
        else {
            serial &+= 1
            queue.priority = serial
            queue.first = first
        }
        queue.last = first
        queue.count += 1
        queue.charge += charge
        queue.bytes += Int(io.size)
        if direct { sockets[target].direct = queue }
        else { sockets[index].outgoing = queue }
        sockets[target].pending += 1
        sockets[target].bytes += Int(io.size)
        sockets[target].revision &+= 1
        return .value(io.size)
    }

    // FreeBSD serves a previously peeked datagram first, then connected
    // senders in order of most recently activated queue, then sendto.
    private mutating func select(_ index: Int) -> Int {
        if let peeked = sockets[index].peeked { return peeked }
        var selected: Int?
        var priority: UInt64 = 0
        for i in 0..<sockets.count where sockets[i].target == index && sockets[i].outgoing.count > 0 {
            if selected == nil || sockets[i].outgoing.priority > priority {
                priority = sockets[i].outgoing.priority
                selected = i
            }
        }
        var queue = selected.map { sockets[$0].outgoing } ?? sockets[index].direct
        let first = dequeue(&queue)
        if let selected { sockets[selected].outgoing = queue }
        else { sockets[index].direct = queue }
        sockets[index].peeked = first
        return first
    }

    mutating func receive(_ index: Int, io: NetworkIO) -> ResultCode {
        guard io.flags & ~0x440092 == 0 else { return .error(45) }
        let peek = io.flags & 2 != 0
        if sockets[index].pending == 0 {
            if sockets[index].reset {
                if !peek { sockets[index].reset = false }
                return .error(54)
            }
            guard io.size == 0 || sockets[index].shutRead else { return .error(35) }
            if io.name != 0 && !UserSpace.write(io.nameLength, 4, { $0.update(repeating: 0) }) { return .error(14) }
            return .value(0)
        }
        let first = select(index)
        let size = blocks[first].length
        defer {
            if !peek {
                sockets[index].peeked = nil
                sockets[index].pending -= 1
                sockets[index].bytes -= size
                release(first)
            }
        }
        let n = min(Int(io.size), size)
        var remaining = n
        var slot = first
        var offset = 0
        for i in 0..<io.count where remaining > 0 {
            let vector = io.vectors[i]
            let count = min(remaining, Int(vector.size))
            if count == 0 { continue }
            guard UserSpace.write(vector.address, UInt64(count), { output in
                for j in 0..<count {
                    if offset == blocks[slot].bytes.count {
                        slot = blocks[slot].continuation!
                        offset = 0
                    }
                    output[j] = blocks[slot].bytes[offset]
                    offset += 1
                }
            }) else { return .error(14) }
            remaining -= count
        }
        if io.name != 0 && !blocks[first].source.store(io.name, length: io.nameLength) { return .error(14) }
        if io.header != 0 {
            if io.name == 0 && !UserSpace.write(io.nameLength, 4, { $0.update(repeating: 0) }) { return .error(14) }
            guard UserSpace.write(io.header + 40, 8, {
                $0.storeLocal(0, 0)
                $0.storeLocal(4, (io.flags & ~16) | (n < size ? 16 : 0))
            }) else { return .error(14) }
        }
        return .value(UInt64(io.flags & 16 != 0 ? size : n))
    }
}
#endif
