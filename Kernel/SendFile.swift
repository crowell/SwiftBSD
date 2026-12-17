// FreeBSD 15.2 sendfile(2). The scheduler owns the cursor, not the process
// fd table. Both open descriptions remain pinned across a blocking write.
// Files and POSIX shm pages are already resident and their bytes are copied
// into the socket ring. No disk I/O, cache hints or SF_SYNC page holds are
// needed here. Never retain a span or user mapping across a suspension.
struct SendFile {
    let input: Int
    let output: Int
    let endpoint: Int
    let vectors: Int?
    var position: Int
    var remaining: Int
    var sent: UInt64 = 0
    var ownsWriter = false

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

        mutating func send(to endpoint: Int, trailers: Bool, sent: inout UInt64) -> UInt64? {
            let limit = trailers ? end : split
            while cursor < limit {
                let v = entries[cursor]
                switch Pipes.write(endpoint, v.address, v.size, file: true) {
                case .error(let e): return e
                case .value(let n):
                    sent += n
                    if n == v.size { cursor += 1 }
                    else {
                        entries[cursor] = Vector(address: v.address + n, size: v.size - n)
                        return 35
                    }
                }
            }
            return nil
        }
    }
}
