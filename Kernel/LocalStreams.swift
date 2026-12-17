#if NETWORK && LOCAL_SOCKETS
// FreeBSD AF_LOCAL stream sockets. Filesystem resolves all paths before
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
    private var size: UInt64 = 16 // FreeBSD sun_noname is a zero-filled struct sockaddr
    private var count = 0

    mutating func load(_ address: UInt64, length: UInt64) -> UInt64? {
        guard length > 2, length <= 106 else { return 22 }
        guard let family = UserSpace.read(address, length, { data in
            size = length
            count = 0
            while count < data.count - 2 && data[count + 2] != 0 {
                bytes[count] = data[count + 2]
                count += 1
            }
            return data[1]
        }) else { return 14 }
        guard family == 1 else { return 47 }
        return count == 0 ? 2 : nil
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

    #if XFCE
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
    #endif

    func write(_ data: inout MutableSpan<UInt8>) {
        data.update(repeating: 0)
        data.storeLocal(4, uid)
        data.storeLocal(8, UInt64(count + 1))
        data.storeLocal(12, group)
        for i in 0..<count { data.storeLocal(16 + 4 * i, UInt64(supplementary[i])) }
        data.storeLocal(80, pid)
    }
}

#if XFCE
// SCM_CREDS accompanies the first byte of a successful sendmsg. A control
// record is a receive boundary, so earlier data cannot acquire a later
// sender's credentials. Bound the metadata independently of the byte queue.
private struct LocalControls {
    private struct Record {
        var offset: Int
        let sender: LocalPeer
    }
    private var records = InlineArray<8, Record?>(repeating: nil)
    private var count = 0

    var full: Bool { count == records.count }
    var first: LocalPeer? { records[0]?.offset == 0 ? records[0]?.sender : nil }

    mutating func append(_ sender: LocalPeer, at offset: Int) {
        records[count] = Record(offset: offset, sender: sender)
        count += 1
    }

    func limit(_ bytes: UInt64) -> UInt64 {
        guard let next = records[first == nil ? 0 : 1] else { return bytes }
        return min(bytes, UInt64(next.offset))
    }

    mutating func consume(_ bytes: Int) {
        if count == 0 || bytes == 0 { return }
        let skip = first == nil ? 0 : 1
        for i in skip..<count {
            records[i]?.offset -= bytes
            if skip == 1 { records[i - 1] = records[i] }
        }
        if skip == 1 {
            count -= 1
            records[count] = nil
        }
    }
}
#endif

// The filesystem owns one entry per open description, plus a reservation
// for each queued connection. Paired stream bytes live in Pipes. No input
// from a network interface or an external address can reach this table.
struct LocalStreams {
    private struct Stream {
        var used = false
        var bound: Int?
        var local = LocalAddress()
        var remote = LocalAddress()
        #if XFCE
        var controls = LocalControls()
        #endif
        var peer: LocalPeer?
        var listener: LocalPeer?
        var endpoint: Int?
        var backlog = 0
        var pending = InlineArray<8, Int>(repeating: 0)
        var waiting = 0
        var noSignal = false
    }
    #if XFCE
    private var streams = InlineArray<80, Stream>(repeating: Stream())
    #else
    private var streams = InlineArray<32, Stream>(repeating: Stream())
    #endif

    mutating func open() -> Int? {
        for i in 0..<streams.count where !streams[i].used {
            streams[i].used = true
            return i
        }
        return nil
    }

    mutating func close(_ index: Int) -> Int? {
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

    func canBind(_ index: Int) -> Bool { streams[index].bound == nil && streams[index].endpoint == nil }

    mutating func bind(_ index: Int, inode: Int, address: LocalAddress) {
        streams[index].bound = inode
        streams[index].local = address
    }

    mutating func listen(_ index: Int, backlog: Int32, credentials: LocalPeer) -> ResultCode {
        guard streams[index].bound != nil, streams[index].endpoint == nil else { return .error(22) }
        let limit = streams[index].pending.count
        streams[index].backlog = backlog < 0 ? limit : min(limit, max(1, Int(backlog)))
        streams[index].listener = credentials
        return .value(0)
    }

    mutating func connect(_ index: Int, inode: Int, credentials: LocalPeer) -> ResultCode {
        guard streams[index].listener == nil else { return .error(45) }
        guard streams[index].endpoint == nil else { return .error(56) }
        for i in 0..<streams.count where streams[i].bound == inode {
            let n = streams[i].waiting
            guard let server = streams[i].listener, n < streams[i].backlog else { return .error(61) }
            guard let child = open() else { return .error(55) }
            guard let (clientEnd, serverEnd) = Pipes.allocate(socket: true) else {
                streams[child].used = false
                return .error(55)
            }
            let local = streams[i].local, remote = streams[index].local
            streams[index].endpoint = clientEnd
            streams[index].remote = local
            streams[index].peer = server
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

    func poll(_ index: Int, _ events: UInt16) -> UInt16 {
        if let endpoint = streams[index].endpoint { return Pipes.poll(endpoint, events) }
        return streams[index].waiting > 0 ? events & 0x41 : 0
    }

    func count(_ index: Int) -> UInt64 {
        guard let endpoint = streams[index].endpoint else { return 0 }
        return Pipes.count(endpoint)
    }

    func suppressesSignal(_ index: Int) -> Bool { streams[index].noSignal }

    private mutating func option(_ index: Int, _ r: UserFrame) -> ResultCode {
        let level = r.x1 & 0xffff_ffff, option = r.x2 & 0xffff_ffff
        if r.x8 == 105 {
            guard level == 0xffff, option == 0x800 else { return .error(42) }
            guard r.x4 & 0xffff_ffff == 4 else { return .error(22) }
            guard let value = UserSpace.read(r.x3, 4, { $0.localWord }) else { return .error(14) }
            streams[index].noSignal = value != 0
            return .value(0)
        }
        let value: UInt64
        var credentials: LocalPeer?
        switch (level, option) {
        case (0xffff, 0x0002): value = streams[index].listener == nil ? 0 : 1
        case (0xffff, 0x0800): value = streams[index].noSignal ? 1 : 0
        case (0xffff, 0x1007): value = 0 // connect and shutdown complete synchronously
        case (0xffff, 0x1008), (0xffff, 0x1019): value = 1 // STREAM and AF_LOCAL
        case (0xffff, 0x1016): value = 0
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

    mutating func call(_ index: Int, _ r: UserFrame, sender: LocalPeer? = nil) -> ResultCode {
        switch r.x8 {
        case 105, 118: return option(index, r)
        case 31, 32:
            if r.x8 == 31 && streams[index].endpoint == nil { return .error(57) }
            let name = r.x8 == 31 ? streams[index].remote : streams[index].local
            return name.store(r.x1, length: r.x2) ? .value(0) : .error(14)
        case 54:
            let bytes = count(index)
            return UserSpace.write(r.x2, 4) { $0.storeLocal(0, bytes) } ? .value(0) : .error(14)
        default: break
        }
        guard let endpoint = streams[index].endpoint else { return .error(57) }
        if r.x8 == 134 {
            let how = UInt32(truncatingIfNeeded: r.x1)
            let result = Pipes.shutdown(endpoint, how)
            #if XFCE
            if case .value = result, how != 1 { streams[index].controls = LocalControls() }
            #endif
            return result
        }
        let receiving = r.x8 == 3 || r.x8 == 27 || r.x8 == 29 || r.x8 == 120
        var io = NetworkIO()
        if let error = io.load(r, receiving: receiving, local: true) { return .error(error) }
        if !receiving {
            guard io.name == 0 else { return .error(56) }
            guard io.flags & ~0x20080 == 0 else { return .error(45) } // NOSIGNAL | DONTWAIT
            #if XFCE
            if io.controlLength != 0 {
                guard let sender, io.size != 0 else { return .error(22) }
                let target = endpoint ^ 1
                for i in 0..<streams.count where streams[i].used && streams[i].endpoint == target {
                    guard !streams[i].controls.full else { return .error(55) } // ENOBUFS
                    let offset = Int(Pipes.count(target))
                    let sent = Pipes.send(endpoint, io)
                    if case .value(let n) = sent, n > 0 { streams[i].controls.append(sender, at: offset) }
                    return sent
                }
                return .error(32)
            }
            #endif
            return Pipes.send(endpoint, io)
        }
        // CMSG_CLOEXEC is harmless because no descriptors are passed.
        guard io.flags & ~0x40082 == 0 else { return .error(45) }
        if io.size == 0 { return .value(0) }
        #if XFCE
        let n = streams[index].controls.limit(min(io.size, Pipes.count(endpoint)))
        #else
        let n = min(io.size, Pipes.count(endpoint))
        #endif
        if n == 0 && Pipes.poll(endpoint, 1) & 1 == 0 { return .error(35) }
        if io.name != 0 && !streams[index].remote.store(io.name, length: io.nameLength) { return .error(14) }
        if io.header != 0 {
            if io.name == 0 && !UserSpace.write(io.header + 8, 4, { $0.update(repeating: 0) }) { return .error(14) }
            guard UserSpace.write(io.header + 40, 8, { $0.update(repeating: 0) }) else { return .error(14) }
        }
        #if XFCE
        if let cred = streams[index].controls.first, n > 0, io.header != 0 {
            let length = io.control == 0 ? 0 : min(104, io.controlLength)
            if length != 0 && !UserSpace.write(io.control, length, { cred.message(&$0) }) { return .error(14) }
            guard UserSpace.write(io.header + 40, 8, {
                $0.storeLocal(0, length)
                $0.storeLocal(4, length < 100 ? 0x20 : 0)
            }) else { return .error(14) }
        }
        let result = Pipes.receive(endpoint, io, Int(n))
        if case .value(let size) = result, size > 0, io.flags & 2 == 0 { streams[index].controls.consume(Int(size)) }
        return result
        #else
        return Pipes.receive(endpoint, io, Int(n))
        #endif
    }
}
#endif
