// FreeBSD pipes and local socket pairs are bidirectional. Each
// endpoint owns its incoming queue. The partner is always index ^ 1.
// A pair can only be reused once both
// endpoints have lost their last reference (including inherited references).
enum Pipes {
    private typealias QueueBytes = InlineArray<32768, UInt8>
    static let socketCapacity = DescriptorCapacity.socketBuffer
    struct Timeouts {
        // SO_SNDTIMEO and SO_RCVTIMEO are per socket. Zero means no deadline.
        var send: UInt64 = 0 // microseconds
        var receive: UInt64 = 0
    }
    static let maxStreamBuffer = UInt64(MemoryLayout<QueueBytes>.size)
    private struct Endpoint {
        var references = 0
        var generation: UInt64 = 0
        var socket = false
        var seqpacket = false
        var datagram = false
        var reset = false
        var sendClosed = false
        // SEQPACKET stores one end bit per ring byte. DGRAM instead needs
        // lengths, including zero. Reuse this storage as a ring of lengths
        // for the 256 short messages that fit FreeBSD's default mbuf limit.
        var first = 0
        var records = 0
        var endings = InlineArray<512, UInt64>(repeating: 0)
        var sendingFile = false
        var receiveClosed = false
        var bytes = QueueBytes(repeating: 0)
        var arrivals: UInt64 = 0
        var drains: UInt64 = 0
        var head = 0
        var used = 0
        var timeouts = Timeouts()
        var sendLimit = UInt32(socketCapacity)
        var limit = Int(socketCapacity)
        // Changing a stream high-water mark must not reinterpret wrapped
        // data. Pipes and datagram sockets retain their original ring size.
        var ringSize: Int { socket && !datagram ? bytes.count : Int(socketCapacity) }
        var space: Int { max(0, limit - used) }

        // FreeBSD 15.2 uipc_soreceive_stream_or_seqpacket stops only
        // at explicit M_EOR. A short receive preserves the unfinished tail.
        func recordEnd() -> Int? {
            if datagram { return records == 0 ? nil : Int(endings[first]) }
            guard seqpacket else { return nil }
            var scanned = 0
            while scanned < used {
                let pos = (head + scanned) % ringSize
                let bit = pos & 63
                let n = min(64 - bit, used - scanned)
                let distance = (endings[pos >> 6] >> bit).trailingZeroBitCount
                if distance < n { return scanned + distance + 1 }
                scanned += n
            }
            return nil
        }

        mutating func discardDatagram() {
            precondition(datagram && records > 0)
            let length = Int(endings[first])
            first = (first + 1) % endings.count
            records -= 1
            head = (head + length) % ringSize
            used -= length
            drains &+= 1
        }

        // The physical ring is a power of two, unlike an adjustable
        // socket high-water mark. Each transfer needs at most two spans.
        mutating func put(_ input: Span<UInt8>, offset: Int) {
            let start = (head + used + offset) & (ringSize - 1)
            let first = min(input.count, ringSize - start)
            var target = bytes.mutableSpan
            Pipes.copy(input.extracting(0..<first), into: &target, at: start)
            if first < input.count {
                Pipes.copy(input.extracting(first..<input.count), into: &target, at: 0)
            }
        }

        // Project the ring in place. A by-value access through MutableSpan
        // can copy the entire endpoint even for a short control message.
        mutating func get(_ output: inout MutableSpan<UInt8>, skip: Int) {
            let start = (head + skip) & (ringSize - 1)
            let first = min(output.count, ringSize - start)
            let source = bytes.span
            Pipes.copy(source.extracting(start..<(start + first)), into: &output, at: 0)
            if first < output.count {
                Pipes.copy(source.extracting(0..<(output.count - first)), into: &output, at: first)
            }
        }

        mutating func stage(_ address: UInt64, _ length: Int, offset: Int) -> Bool {
            UserSpace.read(address, UInt64(length)) { input in
                put(input, offset: offset)
                return true
            } ?? false
        }
    }

    private static func copy(_ data: Span<UInt8>, into output: inout MutableSpan<UInt8>, at offset: Int) {
        #if hasFeature(Embedded)
        UserSpace.copy(data, into: &output, at: offset)
        #else
        for i in 0..<data.count { output[offset + i] = data[i] }
        #endif
    }

    #if XFCE || NATIVE_DISK
    private typealias Table = InlineArray<384, Endpoint>
    #elseif NETWORK && LOCAL_SOCKETS
    private typealias Table = InlineArray<32, Endpoint>
    #else
    private typealias Table = InlineArray<8, Endpoint>
    #endif
    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var table = Table(repeating: Endpoint())
    #else
    private static var table = Table(repeating: Endpoint())
    #endif

    #if hasFeature(Embedded)
    // Pair indices stay valid until all CPUs have joined. Exclusive
    // dispatch may borrow the table. Shared handlers claim both endpoints
    // under one pair number and borrow just their own queue.
    private nonisolated(unsafe) static var live: UnsafeMutableBufferPointer<Endpoint>?

    static func pin(_ body: () -> Void) {
        var bytes = unsafe table.mutableSpan
        bytes.withUnsafeMutableBufferPointer { buffer in
            unsafe live = buffer
            defer { unsafe live = nil }
            body()
        }
    }

    static func transfer(_ index: Int, vm: Int, writing: Bool, address: UInt64, count: Int) -> UInt64? {
        let endpoints = unsafe live!
        let peer = index ^ 1
        // Datagram boundaries, EOF, partial writes and blocked continuations
        // use the existing handlers. Never commit a prefix before fallback.
        guard count > 0, unsafe endpoints[peer].references > 0,
              !(unsafe endpoints[index].datagram), !(unsafe endpoints[index].seqpacket),
              !(unsafe endpoints[index].sendingFile), !(unsafe endpoints[index].sendClosed),
              !(unsafe endpoints[peer].receiveClosed) else { return nil }
        let target = writing ? peer : index
        let used = unsafe endpoints[target].used
        let capacity = unsafe endpoints[target].ringSize
        let head = unsafe endpoints[target].head
        if writing {
            guard unsafe endpoints[target].space >= count else { return nil }
            guard UserSpace.residentInput(vm, address, count, { data in
                unsafe endpoints[target].put(data, offset: 0)
            }) else { return nil }
            unsafe endpoints[target].used += count
            unsafe endpoints[target].arrivals &+= 1
            return UInt64(count)
        }
        let n = min(count, used)
        guard n > 0, UserSpace.residentOutput(vm, address, n, { output in
            unsafe endpoints[target].get(&output, skip: 0)
        }) else { return nil }
        unsafe endpoints[target].head = (head + n) % capacity
        unsafe endpoints[target].used -= n
        unsafe endpoints[target].drains &+= 1
        return UInt64(n)
    }
    #endif

    private static func access<T>(_ body: (inout MutableSpan<Endpoint>) -> T) -> T {
        #if hasFeature(Embedded)
        if let buffer = unsafe live {
            var span = unsafe buffer.mutableSpan
            return body(&span)
        }
        var span = unsafe table.mutableSpan
        #else
        var span = table.mutableSpan
        #endif
        return body(&span)
    }

    static func allocate(socket: Bool = false, seqpacket: Bool = false, datagram: Bool = false) -> (Int, Int)? {
        access { entries in
            for i in 0..<entries.count where i & 1 == 0 {
                if entries[i].references != 0 || entries[i + 1].references != 0 { continue }
                for j in i...(i + 1) {
                    entries[j].references = 1
                    entries[j].socket = socket
                    entries[j].seqpacket = seqpacket
                    if seqpacket { entries[j].endings = .init(repeating: 0) }
                    entries[j].datagram = datagram
                    entries[j].reset = false
                    entries[j].sendClosed = false
                    entries[j].first = 0
                    entries[j].records = 0
                    entries[j].receiveClosed = false
                    entries[j].used = 0
                    entries[j].timeouts = Timeouts()
                    entries[j].sendLimit = UInt32(socketCapacity)
                    entries[j].limit = Int(socketCapacity)
                    entries[j].head = 0
                }
                return (i, i + 1)
            }
            return nil
        }
    }

    // A pair's two buffers remain reserved until both endpoints close.
    // Charge the first live endpoint only, excluding socket transports.
    static func reserved(_ index: Int) -> UInt64 {
        access { entries in
            if entries[index].socket || (index & 1 != 0 && entries[index ^ 1].references != 0) { return 0 }
            return UInt64(entries[index].ringSize * 2)
        }
    }

    static func retain(_ index: Int) {
        access { entries in
            precondition(entries[index].references > 0)
            entries[index].references += 1
        }
    }

    // Named pipes use only the even endpoint's buffer. Each open file
    // description contributes a reader, a writer, or both (O_RDWR).
    struct FIFO {
        let input: Int
        var output: Int { input ^ 1 }
        let mode: UInt32
        private let waitingFor: UInt64?

        private init(_ index: Int, mode: UInt32, generation: UInt64?) {
            input = index
            self.mode = mode
            waitingFor = generation
        }

        // fifo_open waits for a peer to have opened, even if it closes
        // before the scheduler returns to this thread. A fresh nonblocking
        // reader similarly ignores hangup until it has seen its first writer.
        var connected: Bool {
            guard let waitingFor else { return true }
            return access { $0[mode == 1 ? input : output].generation != waitingFor }
        }

        enum Open { case error(UInt64), opened(FIFO) }
        static func open(_ existing: Int?, flags: UInt32) -> Open {
            let mode = flags & 3
            let noWait = mode == 1 && flags & 4 != 0
            if existing == nil && noWait { return .error(6) } // ENXIO
            guard let i = existing ?? allocate()?.0 else { return .error(23) }
            return access { entries in
                if existing == nil {
                    entries[i].references = 0
                    entries[i + 1].references = 0
                }
                if noWait && entries[i].references == 0 { return .error(6) }
                if mode != 1 {
                    entries[i].references += 1
                    entries[i].generation &+= 1
                    entries[i].drains &+= 1
                }
                if mode != 0 {
                    entries[i + 1].references += 1
                    entries[i + 1].generation &+= 1
                    entries[i].arrivals &+= 1
                }
                let peer = mode == 1 ? i : i + 1
                let gen = entries[peer].references == 0 ? entries[peer].generation : nil
                return .opened(FIFO(i, mode: mode, generation: gen))
            }
        }

        // Keep unread data while either side remains open. The final
        // close detaches the queue from its inode and makes the pair free.
        func close() -> Bool {
            if mode != 1 { release(input) }
            if mode != 0 { release(output) }
            return access { $0[input].references == 0 && $0[output].references == 0 }
        }

        func poll(_ events: UInt16) -> UInt16 {
            var ready: UInt16 = 0
            if mode != 1 {
                let interest = events & 0x2041 | (connected ? 0 : 0x2000)
                ready |= Pipes.poll(input, interest)
            }
            if mode != 0 { ready |= Pipes.poll(output, events & 0x2004) }
            return ready
        }
    }

    // A reference held by a sleeping syscall may be the last one. Its
    // release can happen on signal delivery or thread exit, outside close.
    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var peerClosed = false
    static func takePeerClose() -> Bool {
        guard unsafe peerClosed else { return false }
        unsafe peerClosed = false
        return true
    }
    #endif

    static func release(_ index: Int) {
        access { entries in
            precondition(entries[index].references > 0)
            entries[index].references -= 1
            if entries[index].references == 0 {
                #if hasFeature(Embedded)
                unsafe peerClosed = true
                #endif
                if entries[index].datagram { entries[index ^ 1].reset = true }
                entries[index ^ 1].arrivals &+= 1
                entries[index].drains &+= 1
            }
        }
    }

    // Poll/select/kevent can register several endpoints. The upper bound
    // matches the largest table above, with independent read/write lanes.
    struct Interests {
        var regularFile = false
        private var bits = InlineArray<12, UInt64>(repeating: 0)
        mutating func watch(_ index: Int, writing: Bool) {
            let word = index >> 6
            bits[word * 2 + (writing ? 1 : 0)] |= 1 << (index & 63)
        }
        func contains(_ index: Int, writing: Bool) -> Bool {
            bits[(index >> 6) * 2 + (writing ? 1 : 0)] & (1 << (index & 63)) != 0
        }
    }

    // The poll low-water mark is not the condition for a blocked write.
    // A short atomic write needs its whole payload. A large one can
    // continue on the first free byte. A closed peer always makes progress.
    static func canRetry(_ index: Int, writing: Bool, remaining: UInt64) -> Bool {
        access { entries in
            let peer = index ^ 1
            if entries[peer].references == 0 { return true }
            if !writing { return entries[index].used != 0 || entries[index].receiveClosed }
            if entries[peer].receiveClosed { return true }
            if entries[index].sendingFile { return false }
            let needed = remaining > pipeBuffer ? 1 : max(1, Int(remaining))
            return entries[peer].space >= needed
        }
    }

    static func event(_ index: Int, writing: Bool) -> (data: UInt64, ready: Bool, eof: Bool, revision: UInt64) {
        access { entries in
            let peer = index ^ 1
            if entries[index].datagram {
                if writing { return (socketCapacity, true, entries[index].sendClosed, entries[peer].drains) }
                return (UInt64(entries[index].used), entries[index].records > 0 || entries[index].reset,
                        entries[index].receiveClosed, entries[index].arrivals)
            }
            let destination = writing ? peer : index
            let eof = entries[peer].references == 0 || entries[destination].receiveClosed
            if writing {
                let space = entries[peer].space
                return (UInt64(space), space >= (entries[index].socket ? 1 : pipeBuffer), eof, entries[peer].drains)
            }
            let count = entries[index].used
            return (UInt64(count), count > 0, eof, entries[index].arrivals)
        }
    }

    static func withTimeouts<T>(_ index: Int, _ body: (inout Timeouts) -> T) -> T {
        access { body(&$0[index].timeouts) }
    }

    static func sendLimit(_ index: Int, _ limit: UInt64) {
        access { entries in
            precondition(limit > 0 && limit <= entries[index].ringSize)
            entries[index].sendLimit = UInt32(limit)
        }
    }

    static func receiveLimit(_ index: Int, _ limit: UInt64) {
        access { entries in
            precondition(limit > 0 && limit <= entries[index].ringSize)
            if entries[index].limit < limit { entries[index].drains &+= 1 }
            entries[index].limit = Int(limit)
        }
    }

    static func count(_ index: Int) -> UInt64 {
        access { UInt64($0[index].used) }
    }

    // FreeBSD's soo_stat and uipc_sense expose the remaining readable
    // data, sender high-water mark and S_IFSOCK. The local stream protocol
    // records SHUT_WR on the receiver, not the sender's buffer.
    static func socketInfo(_ index: Int) -> (mode: UInt64, capacity: UInt64, receive: UInt64,
                                            seqpacket: Bool, datagram: Bool, connected: Bool)? {
        access { entries in
            guard entries[index].socket else { return nil }
            let connected = entries[index ^ 1].references != 0
            let datagram = entries[index].datagram
            let eof = entries[index].receiveClosed || (!datagram && !connected)
            let readable = !eof || entries[index].used > 0
            return (readable ? 0o140666 : 0o140222, UInt64(entries[index].sendLimit),
                    UInt64(entries[index].limit), entries[index].seqpacket, datagram, connected)
        }
    }

    static func takeError(_ index: Int) -> UInt64 {
        access { entries in
            guard entries[index].reset else { return 0 }
            entries[index].reset = false
            return 54 // ECONNRESET
        }
    }

    // A local SHUT_RD discards pending input. The peer's SHUT_WR instead
    // lets the reader drain every byte sent before EOF.
    static func shutdown(_ index: Int, _ how: UInt32) -> ResultCode {
        guard how <= 2 else { return .error(22) }
        return access { entries in
            guard entries[index].socket else { return .error(38) }
            guard entries[index ^ 1].references > 0 else { return .error(57) }
            if entries[index].datagram {
                // Datagram shutdown changes local state only. Connected
                // peers may still send after SHUT_RD (uipc_sosend_dgram).
                if how != 0 { entries[index].sendClosed = true }
            } else if how != 0 {
                entries[index ^ 1].receiveClosed = true
                entries[index ^ 1].arrivals &+= 1
                entries[index ^ 1].drains &+= 1
            }
            if how != 1 {
                entries[index].receiveClosed = true
                entries[index].arrivals &+= 1
                entries[index].drains &+= 1
                entries[index].used = 0
                entries[index].head = 0
                entries[index].records = 0
            }
            return .value(0)
        }
    }

    static func recordEnd(_ index: Int) -> Int? { access { $0[index].recordEnd() } }

    // MSG_WAITALL on a sequenced packet stops at the first record,
    // EOF, or the requested length. Return a partial read when the
    // sender would otherwise block on a full receive queue.
    static func waitForRecord(_ index: Int, bytes: UInt64) -> Bool {
        access { entries in
            entries[index].seqpacket && !entries[index].receiveClosed &&
                entries[index ^ 1].references > 0 && entries[index].used < bytes &&
                entries[index].space > 0 && entries[index].recordEnd() == nil
        }
    }

    static func discardDatagram(_ index: Int) { access { $0[index].discardDatagram() } }

    static func read(_ index: Int, _ address: UInt64, _ count: UInt64, peek: Bool = false,
                     skip: Int = 0, truncate: Bool = false) -> ResultCode {
        guard count <= Int.max else { return .error(22) }
        return access { entries in
            let datagram = entries[index].datagram
            if !datagram && count == 0 { return .value(0) }
            let end = entries[index].recordEnd()
            if datagram && end == nil {
                if entries[index].reset {
                    if !peek { entries[index].reset = false }
                    return .error(54)
                }
                return count == 0 || entries[index].receiveClosed ? .value(0) : .error(35)
            }
            let available = end ?? entries[index].used
            guard skip >= 0, skip <= available, peek || skip == 0 else { return .error(22) }
            let n = min(Int(count), available - skip)
            if n == 0 && !datagram {
                let eof = entries[index].receiveClosed || entries[index ^ 1].references == 0
                return eof ? .value(0) : .error(35)
            }
            let capacity = entries[index].ringSize
            let head = entries[index].head
            let copied = n == 0 || UserSpace.write(address, UInt64(n), { output in
                entries[index].get(&output, skip: skip)
            })
            if datagram {
                if !peek { entries[index].discardDatagram() }
                return copied ? .value(UInt64(truncate ? available : n)) : .error(14)
            }
            guard copied else { return .error(14) }
            if !peek {
                if end == n {
                    let pos = (head + n - 1) % capacity
                    entries[index].endings[pos >> 6] &= ~(UInt64(1) << (pos & 63))
                }
                entries[index].head = (head + n) % capacity
                entries[index].used -= n
                if n > 0 { entries[index].drains &+= 1 }
            }
            return .value(UInt64(n))
        }
    }

    // sys/kern/sys_pipe.c: POLLOUT requires at least PIPE_BUF free
    // bytes. pollscan suppresses POLLOUT when it reports a hangup.
    static func poll(_ index: Int, _ events: UInt16) -> UInt16 {
        access { entries in
            let peer = index ^ 1
            let closed = entries[peer].references == 0
            if entries[index].datagram {
                let input = entries[index].records > 0 || entries[index].reset || entries[index].receiveClosed
                return events & (input ? 0x45 : 4)
            }
            // uipc_sopoll_stream_or_seqpacket tests a one-byte receive
            // low-water mark. POLLRDHUP tracks the incoming direction.
            if entries[index].socket {
                var ready: UInt16 = closed ? 0x10 : 0
                if closed || entries[index].receiveClosed { ready |= events & 0x4041 }
                else if entries[index].used > 0 { ready |= events & 0x41 }
                if !closed && events & 4 != 0 {
                    if entries[peer].receiveClosed { ready |= 0x10 }
                    else if entries[peer].space != 0 { ready |= 4 }
                }
                return ready
            }
            if closed && events & 0x2000 == 0 { return (events & 0x41) | 0x10 } // POLLINIGNEOF, POLLHUP
            var ready: UInt16 = entries[index].used > 0 ? events & 0x41 : 0
            if closed || entries[peer].space >= pipeBuffer {
                ready |= events & 4
            }
            return ready
        }
    }

    private static let pipeBuffer = 512 // PIPE_BUF, sys/sys/syslimits.h

    // Publish only after every byte has been copied. An error in a later
    // iovec leaves the queue unchanged, even when the ring wraps around.
    private static func enqueue(_ index: Int, _ count: Int, file: Bool = false, eor: Bool = false,
                                _ stage: (inout Endpoint, Int) -> Bool) -> ResultCode {
        let peer = index ^ 1
        return access { entries in
            if entries[index].datagram {
                // unpdg_maxdgram, plus one 16-byte unnamed sockaddr per
                // datagram against the sender's 16 KiB high-water mark.
                guard count <= 8192 else { return .error(40) }
                if entries[index].sendClosed { return .error(32) }
                if entries[index].reset {
                    entries[index].reset = false
                    return .error(54)
                }
                guard entries[peer].references != 0 else { return .error(39) }
                let records = entries[peer].records
                guard records < 256,
                      entries[peer].used + count + 16 * (records + 1) <= entries[peer].ringSize
                    else { return .error(55) }
                guard count == 0 || stage(&entries[peer], count) else { return .error(14) }
                let slot = (entries[peer].first + records) % entries[peer].endings.count
                entries[peer].endings[slot] = UInt64(count)
                entries[peer].records += 1
                entries[peer].used += count
                entries[peer].arrivals &+= 1
                return .value(UInt64(count))
            }
            if count == 0 { return .value(0) }
            if !file && entries[index].sendingFile { return .error(35) }
            guard entries[peer].references > 0, !entries[peer].receiveClosed else { return .error(32) } // EPIPE
            let n = min(count, entries[peer].space)
            if n == 0 || (!entries[index].socket && count <= pipeBuffer && n < count) { return .error(35) }
            guard stage(&entries[peer], n) else { return .error(14) }
            entries[peer].used += n
            if eor && n == count && entries[peer].seqpacket {
                let pos = (entries[peer].head + entries[peer].used - 1) % entries[peer].ringSize
                entries[peer].endings[pos >> 6] |= UInt64(1) << (pos & 63)
            }
            entries[peer].arrivals &+= 1
            return .value(UInt64(n))
        }
    }

    #if NETWORK && LOCAL_SOCKETS
    // Snapshot of validated iovecs from NetworkIO. Publish or dequeue
    // data only after the whole transfer succeeds, including across wrap.
    static func send(_ index: Int, _ io: NetworkIO) -> ResultCode {
        enqueue(index, Int(io.size), eor: io.flags & 8 != 0) { queue, n in
            var offset = 0
            for i in 0..<io.count {
                let vector = io.vectors[i]
                let length = min(Int(vector.size), n - offset)
                if length != 0 && !queue.stage(vector.address, length, offset: offset) { return false }
                offset += length
                if offset == n { break }
            }
            return true
        }
    }

    static func receive(_ index: Int, _ io: NetworkIO, _ n: Int) -> ResultCode {
        access { entries in
            precondition(n >= 0 && n <= entries[index].used && n <= io.size)
            let capacity = entries[index].ringSize
            let head = entries[index].head
            var offset = 0
            for i in 0..<io.count where offset < n {
                let vector = io.vectors[i]
                let length = min(Int(vector.size), n - offset)
                if length != 0 && !UserSpace.write(vector.address, UInt64(length), { data in
                    for j in 0..<length { data[j] = entries[index].bytes[(head + offset + j) & (capacity - 1)] }
                }) { return .error(14) }
                offset += length
            }
            if io.flags & 2 == 0 {
                if n > 0 && entries[index].seqpacket {
                    let pos = (head + n - 1) % capacity
                    entries[index].endings[pos >> 6] &= ~(UInt64(1) << (pos & 63))
                }
                entries[index].head = (head + n) % capacity
                entries[index].used -= n
                if n > 0 { entries[index].drains &+= 1 }
            }
            return .value(UInt64(n))
        }
    }

    #endif
    // A blocked sendfile owns this direction only. Ordinary writes and
    // other senders must not interleave with the unfinished byte stream.
    static func claimWriter(_ index: Int) -> Bool {
        access { entries in
            if entries[index].sendingFile { return false }
            entries[index].sendingFile = true
            return true
        }
    }

    static func releaseWriter(_ index: Int) {
        access { $0[index].sendingFile = false }
    }

    // uipc_sendfile_wait waits for the requested amount or half of the
    // receive high-water mark. A read on the peer wakes the scheduler.
    static func sendFileWait(_ index: Int, need: Int) -> UInt64? {
        access { entries in
            let peer = index ^ 1
            guard entries[peer].references != 0 else { return 57 }
            guard !entries[peer].receiveClosed else { return 32 }
            let capacity = entries[peer].limit
            return capacity - entries[peer].used < min(need, max(1, capacity / 2)) ? 35 : nil
        }
    }

    // File data is already a trusted, bounded span. Split once at ring
    // wrap instead of doing a modulo per byte or staging through userspace.
    static func sendFile(_ index: Int, _ bytes: Span<UInt8>) -> ResultCode {
        enqueue(index, bytes.count, file: true) { queue, n in
            let capacity = queue.ringSize
            let start = (queue.head + queue.used) % capacity
            let first = min(n, capacity - start)
            for i in 0..<first { queue.bytes[start + i] = bytes[i] }
            for i in first..<n { queue.bytes[i - first] = bytes[i] }
            return true
        }
    }

    static func write(_ index: Int, _ address: UInt64, _ count: UInt64,
                      file: Bool = false, eor: Bool = false) -> ResultCode {
        guard count <= Int.max else { return .error(22) }
        return enqueue(index, Int(count), file: file, eor: eor) { queue, n in queue.stage(address, n, offset: 0) }
    }

    #if hasFeature(Embedded)
    static func writev(_ index: Int, _ vectors: UserSpace.PipeVectors,
                       written: UInt64) -> ResultCode {
        precondition(written <= vectors.total)
        return enqueue(index, Int(vectors.total - written)) { queue, n in
            var skip = written
            var copied = 0
            for i in 0..<vectors.count {
                let part = vectors.element(i)
                if skip >= part.length { skip -= part.length; continue }
                let length = min(Int(part.length - skip), n - copied)
                guard part.address <= UInt64.max - skip,
                      queue.stage(part.address + skip, length, offset: copied) else { return false }
                skip = 0
                copied += length
                if copied == n { return true }
            }
            return false
        }
    }
    #endif

    static func writev(_ index: Int, _ address: UInt64, _ count: UInt64, eor: Bool = false) -> ResultCode {
        guard count <= 1024 else { return .error(22) }
        if count == 0 { return write(index, 0, 0) }
        return UserSpace.read(address, count * 16) { vectors -> ResultCode in
            func word(_ offset: Int) -> UInt64 {
                var value: UInt64 = 0
                for i in 0..<8 { value |= UInt64(vectors[offset + i]) << (8 * i) }
                return value
            }
            var total = 0
            for i in 0..<Int(count) {
                let length = word(i * 16 + 8)
                guard length <= Int.max - total else { return .error(22) }
                total += Int(length)
            }
            return enqueue(index, total, eor: eor) { queue, n in
                var copied = 0
                for i in 0..<Int(count) {
                    let length = min(Int(word(i * 16 + 8)), n - copied)
                    if length > 0 && !queue.stage(word(i * 16), length, offset: copied) { return false }
                    copied += length
                    if copied == n { break }
                }
                return true
            }
        } ?? .error(14)
    }
}
