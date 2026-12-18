// FreeBSD 15.2 sendfile(2). The scheduler owns the cursor, not the process
// fd table. Both open descriptions remain pinned across a blocking write.
// Copy each bounded file window or POSIX shm page into the socket ring.
// Never retain a span or user mapping across a suspension.
struct SendFile {
    let input: Int
    let output: Int
    let endpoint: Target
    let vectors: Int?
    var position: Int
    var remaining: Int
    var sent: UInt64 = 0
    var ownsWriter = false

    // Targets refer to pinned open descriptions. Retaining the output
    // keeps its ring and writer lock alive while this syscall is asleep.
    enum Target {
        case pipe(Int)
        #if NETWORK
        case tcp(Int)
        #endif

        func claim() -> Bool {
            switch self {
            case .pipe(let i): return Pipes.claimWriter(i)
            #if NETWORK
            case .tcp(let i): return Network.claimWriter(i)
            #endif
            }
        }

        func release() {
            switch self {
            case .pipe(let i): Pipes.releaseWriter(i)
            #if NETWORK
            case .tcp(let i): Network.releaseWriter(i)
            #endif
            }
        }

        func send(_ bytes: Span<UInt8>) -> ResultCode {
            switch self {
            case .pipe(let i): return Pipes.sendFile(i, bytes)
            #if NETWORK
            case .tcp(let i): return Network.sendFile(i, bytes)
            #endif
            }
        }

        func write(_ address: UInt64, _ size: UInt64) -> ResultCode {
            switch self {
            case .pipe(let i): return Pipes.write(i, address, size, file: true)
            #if NETWORK
            case .tcp(let i):
                return UserSpace.read(address, min(16384, size), { Network.sendFile(i, $0) }) ?? .error(14)
            #endif
            }
        }
    }

    struct Vector {
        var address: UInt64 = 0
        var size: UInt64 = 0
    }

    // A bounded pool of snapshots for optional sf_hdtr. Keep both lists
    // off the kernel stack and out of the per-thread register save area.
    struct Vectors {
        var active = false
        private var entries = InlineArray<2048, Vector>(repeating: Vector())
        private var cursor = 0
        private var split = 0
        private var end = 0

        mutating func load(_ hdtr: UInt64, payload: Int) -> UInt64? {
            guard let pair = UserSpace.read(hdtr, 32, { bytes in
                (bytes.littleWord(at: 0), bytes.littleWord(at: 8) & 0xffff_ffff,
                 bytes.littleWord(at: 16), bytes.littleWord(at: 24) & 0xffff_ffff)
            }) else { return 14 }
            var room = UInt64(Int.max - payload)
            end = 0
            if let error = append(pair.0, pair.1, room: &room) { return error }
            split = end
            if let error = append(pair.2, pair.3, room: &room) { return error }
            // vn_sendfile builds headers only inside its payload loop.
            cursor = payload == 0 ? split : 0
            active = true
            return nil
        }

        private mutating func append(_ address: UInt64, _ count: UInt64, room: inout UInt64) -> UInt64? {
            if address == 0 || count == 0 { return nil }
            guard count <= 1024 else { return 22 }
            guard let ok = UserSpace.read(address, count * 16, { list in
                for i in 0..<Int(count) {
                    let length = list.littleWord(at: 16 * i + 8)
                    if length == 0 { continue }
                    let pointer = list.littleWord(at: 16 * i)
                    guard length <= room, pointer <= UInt64.max - length else { return false }
                    room -= length
                    entries[end] = Vector(address: pointer, size: length)
                    end += 1
                }
                return true
            }) else { return 14 }
            return ok ? nil : 22
        }

        mutating func send(to endpoint: Target, trailers: Bool, sent: inout UInt64) -> UInt64? {
            let limit = trailers ? end : split
            while cursor < limit {
                let v = entries[cursor]
                switch endpoint.write(v.address, v.size) {
                case .error(let e): return e
                case .value(let n):
                    sent += n
                    if n == v.size { cursor += 1 }
                    else {
                        guard n != 0 else { return 35 }
                        entries[cursor] = Vector(address: v.address + n, size: v.size - n)
                        // A bounded copy may leave room in the peer ring.
                        // Wait only when the next write actually blocks.
                    }
                }
            }
            return nil
        }
    }
}
