enum ResultCode: Equatable { case value(UInt64), error(UInt64) }

enum UserSpace {
    static var memory = (0..<32768).map { UInt8(truncatingIfNeeded: $0 % 251) }

    static func read<T>(_ address: UInt64, _ count: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard address < memory.count, count <= memory.count - Int(address) else { return nil }
        return body(memory.span.extracting(Int(address)..<Int(address + count)))
    }

    static func write(_ address: UInt64, _ count: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard address < memory.count, count <= memory.count - Int(address) else { return false }
        var buffer = memory.mutableSpan
        var output = buffer._mutatingExtracting(Int(address)..<Int(address + count))
        body(&output)
        return true
    }
}

@main
struct PipeTests {
    static func main() {
        var interests = Pipes.Interests()
        interests.watch(383, writing: true)
        interests.watch(0, writing: false)
        precondition(interests.contains(383, writing: true) && !interests.contains(383, writing: false))
        precondition(interests.contains(0, writing: false) && !interests.contains(64, writing: false))
        let (a, b) = Pipes.allocate()!
        precondition(!Pipes.canRetry(b, writing: false, remaining: 1))
        precondition(Pipes.read(a, 0, 1) == .error(35))
        precondition(Pipes.write(a, .max, 1) == .error(14))
        precondition(Pipes.count(b) == 0)
        precondition(Pipes.write(a, 0, 16383) == .value(16383))
        precondition(Pipes.canRetry(b, writing: false, remaining: 1))
        precondition(!Pipes.canRetry(a, writing: true, remaining: 2))
        precondition(Pipes.canRetry(a, writing: true, remaining: 513))
        precondition(Pipes.write(a, 0, 2) == .error(35))
        precondition(Pipes.write(a, 16383, 513) == .value(1))
        precondition(Pipes.read(b, .max, 9) == .error(14))
        precondition(Pipes.count(b) == 16384)
        precondition(Pipes.read(b, 16384, 6000) == .value(6000))
        precondition(Pipes.write(a, 0, 6000) == .value(6000))
        precondition(Pipes.read(b, 16384, 20000) == .value(16384))
        let input = Array(UserSpace.memory.prefix(16384))
        precondition(UserSpace.memory.suffix(16384).elementsEqual(input.dropFirst(6000) + input.prefix(6000)))
        precondition(Pipes.write(b, 4, 10) == .value(10))
        Pipes.retain(b)
        Pipes.release(b)
        precondition(Pipes.read(a, 10, 11) == .value(10))
        precondition(Pipes.read(a, 10, 1) == .error(35))
        // The sum of all iovec lengths controls PIPE_BUF atomicity. The
        // first part fits but neither part may appear until both fit.
        func iovec(_ at: Int, _ address: UInt64, _ length: UInt64) {
            for i in 0..<8 {
                UserSpace.memory[at + i] = UInt8(truncatingIfNeeded: address >> (8 * i))
                UserSpace.memory[at + 8 + i] = UInt8(truncatingIfNeeded: length >> (8 * i))
            }
        }
        iovec(20000, 100, 256)
        iovec(20016, 500, 256)
        precondition(Pipes.poll(a, 0x45) == 4)
        precondition(Pipes.write(a, 0, 15873) == .value(15873))
        precondition(Pipes.poll(a, 0x45) == 0 && Pipes.poll(b, 0x41) == 0x41)
        precondition(Pipes.writev(a, 20000, 2) == .error(35))
        precondition(Pipes.count(b) == 15873)
        precondition(Pipes.read(b, 30000, 1) == .value(1))
        precondition(Pipes.poll(a, 4) == 4)
        precondition(Pipes.writev(a, 20000, 2) == .value(512))
        precondition(Pipes.read(b, 1000, 15872) == .value(15872))
        precondition(Pipes.read(b, 18000, 512) == .value(512))
        let parts = UserSpace.memory[100..<356] + UserSpace.memory[500..<756]
        precondition(UserSpace.memory[18000..<18512].elementsEqual(parts))

        // A bad later vector must not publish preceding bytes. A long
        // (> PIPE_BUF) write may return a partial count instead.
        iovec(20016, .max, 2)
        precondition(Pipes.writev(a, 20000, 2) == .error(14) && Pipes.count(b) == 0)
        precondition(Pipes.writev(a, .max, 0) == .value(0))
        precondition(Pipes.writev(a, .max, 1) == .error(14))
        precondition(Pipes.writev(a, 20000, 1025) == .error(22))
        iovec(20016, 0, UInt64(Int.max))
        precondition(Pipes.writev(a, 20000, 2) == .error(22))
        iovec(20016, 500, 257)
        precondition(Pipes.write(a, 0, 16084) == .value(16084))
        precondition(Pipes.writev(a, 20000, 2) == .value(300))
        precondition(Pipes.read(b, 0, 16384) == .value(16384))
        Pipes.release(b)
        precondition(Pipes.poll(a, 0x45) == 0x51 && Pipes.poll(a, 0) == 0x10)
        precondition(Pipes.poll(a, 0x2001) == 0)
        precondition(Pipes.writev(a, 20000, 2) == .error(32))
        precondition(Pipes.write(a, 0, 1) == .error(32))
        precondition(Pipes.read(a, 0, 1) == .value(0))
        var others = [(Int, Int)]()
        for _ in 0..<3 { others.append(Pipes.allocate()!) }
        precondition(Pipes.allocate() == nil)
        Pipes.release(a)
        let (x, y) = Pipes.allocate()!
        precondition(Pipes.count(x) == 0 && Pipes.count(y) == 0)
        for (i, j) in others + [(x, y)] { Pipes.release(i); Pipes.release(j) }

        // A one-byte receive buffer still has a nonzero sendfile
        // wake threshold. Growing a full ring restores writability.
        let (writer, reader) = Pipes.allocate(socket: true)!
        Pipes.receiveLimit(reader, 1)
        precondition(Pipes.write(writer, 0, 2) == .value(1))
        precondition(Pipes.sendFileWait(writer, need: 2) == 35)
        precondition(Pipes.poll(writer, 4) == 0)
        Pipes.receiveLimit(reader, 2)
        precondition(Pipes.sendFileWait(writer, need: 2) == nil)
        precondition(Pipes.poll(writer, 4) == 4)
        Pipes.release(writer)
        Pipes.release(reader)

        // Stream sockets make progress below PIPE_BUF, even when an iovec
        // crosses the remaining queue capacity. Peek must not advance head.
        let (sender, receiver) = Pipes.allocate(socket: true)!
        iovec(20000, 100, 2)
        iovec(20016, 500, 2)
        precondition(Pipes.write(sender, 0, 16381) == .value(16381))
        precondition(Pipes.poll(sender, 4) == 4)
        precondition(Pipes.writev(sender, 20000, 2) == .value(3))
        precondition(Pipes.poll(sender, 4) == 0)
        precondition(Pipes.read(receiver, 16384, 16381) == .value(16381))
        precondition(Pipes.write(sender, 200, 1) == .value(1))
        let sample = [100, 101, 500, 200].map { UserSpace.memory[$0] }
        precondition(Pipes.read(receiver, .max, 4, peek: true) == .error(14))
        precondition(Pipes.read(receiver, 20000, 4, peek: true) == .value(4))
        precondition(UserSpace.memory[20000..<20004].elementsEqual(sample))
        precondition(Pipes.shutdown(sender, 1) == .value(0))
        precondition(Pipes.count(receiver) == 4 && Pipes.poll(receiver, 0x4045) == 0x4045)
        precondition(Pipes.read(receiver, 21000, 5) == .value(4))
        precondition(UserSpace.memory[21000..<21004].elementsEqual(sample))
        precondition(Pipes.read(receiver, 21000, 1) == .value(0))
        precondition(Pipes.write(sender, 1, 1) == .error(32))
        precondition(Pipes.write(receiver, 1, 1) == .value(1))
        precondition(Pipes.shutdown(sender, 2) == .value(0) && Pipes.count(sender) == 0)
        precondition(Pipes.write(receiver, 1, 1) == .error(32))
        Pipes.release(sender)
        precondition(Pipes.poll(receiver, 0x6045) == 0x4051)
        Pipes.release(receiver)

        // Reusing a socket slot as a pipe must clear both half-closes.
        let (i, j) = Pipes.allocate()!
        precondition(i == sender && j == receiver && Pipes.socketInfo(i) == nil)
        precondition(Pipes.shutdown(i, 1) == .error(38))
        precondition(Pipes.write(i, 1, 1) == .value(1) && Pipes.write(j, 2, 1) == .value(1))
        Pipes.release(i)
        Pipes.release(j)
        // Explicit EOR at the ring boundary and after wrap. A short
        // receive must leave both the data and its eventual EOR intact.
        let (w, r) = Pipes.allocate(socket: true, seqpacket: true)!
        precondition(Pipes.write(w, 0, 16382) == .value(16382))
        precondition(Pipes.read(r, 16384, 16382) == .value(16382))
        precondition(Pipes.write(w, 1, 2, eor: true) == .value(2))
        precondition(Pipes.write(w, 2, 65, eor: true) == .value(65))
        precondition(Pipes.recordEnd(r) == 2)
        precondition(Pipes.read(r, 17000, 100, peek: true) == .value(2) && Pipes.count(r) == 67)
        precondition(Pipes.read(r, 17000, 1) == .value(1) && Pipes.recordEnd(r) == 1)
        precondition(Pipes.read(r, 17000, 100) == .value(1) && Pipes.recordEnd(r) == 65)
        precondition(Pipes.read(r, 17000, 100) == .value(65) && Pipes.recordEnd(r) == nil)
        precondition(Pipes.write(w, 1, 16384) == .value(16384) && Pipes.recordEnd(r) == nil)
        precondition(Pipes.read(r, 16384, 16384) == .value(16384))
        precondition(Pipes.write(w, 3, 64, eor: true) == .value(64))
        Pipes.release(w)
        Pipes.release(r)
        let (fresh, reused) = Pipes.allocate(socket: true, seqpacket: true)!
        precondition(Pipes.write(fresh, 1, 1024) == .value(1024) && Pipes.recordEnd(reused) == nil)
        Pipes.release(fresh)
        Pipes.release(reused)
        // Datagram metadata can wrap independently of payload bytes.
        // Zero-length messages count against the same record capacity.
        let (tx, rx) = Pipes.allocate(socket: true, datagram: true)!
        for n in 0..<256 {
            let length = UInt64(n & 1)
            precondition(Pipes.write(tx, UInt64(n), length) == .value(length))
        }
        precondition(Pipes.write(tx, .max, 0) == .error(55))
        precondition(Pipes.count(rx) == 128 && Pipes.recordEnd(rx) == 0)
        for n in 0..<256 {
            let length = UInt64(n & 1)
            precondition(Pipes.read(rx, 24000, 2) == .value(length))
            if length != 0 { precondition(UserSpace.memory[24000] == UserSpace.memory[n]) }
            precondition(Pipes.write(tx, UInt64(n), 1) == .value(1))
        }
        for n in 0..<256 {
            precondition(Pipes.read(rx, 24000, 2) == .value(1))
            precondition(UserSpace.memory[24000] == UserSpace.memory[n])
        }
        precondition(Pipes.write(tx, 100, 8192) == .value(8192))
        precondition(Pipes.read(rx, 24000, 3, truncate: true) == .value(8192))
        precondition(Pipes.count(rx) == 0)
        precondition(Pipes.write(tx, 100, 8192) == .value(8192))
        precondition(Pipes.read(rx, 16384, 8192) == .value(8192))
        precondition(UserSpace.memory[100..<8292].elementsEqual(UserSpace.memory[16384..<24576]))

        // A fault in the last vector must not publish the first vector.
        iovec(20000, 100, 4)
        iovec(20016, .max, 4)
        precondition(Pipes.writev(tx, 20000, 2) == .error(14))
        precondition(Pipes.recordEnd(rx) == nil)
        precondition(Pipes.shutdown(tx, 1) == .value(0))
        precondition(Pipes.read(rx, 1, 1) == .error(35))
        precondition(Pipes.write(tx, 1, 1) == .error(32))
        precondition(Pipes.write(rx, 1, 1) == .value(1))
        precondition(Pipes.read(tx, 2, 1) == .value(1))
        Pipes.release(tx)
        precondition(Pipes.read(rx, 1, 1, peek: true) == .error(54))
        precondition(Pipes.takeError(rx) == 54 && Pipes.takeError(rx) == 0)
        precondition(Pipes.write(rx, 1, 1) == .error(39))
        Pipes.release(rx)

        print("PASS pipe, stream, datagram and sequenced socket queues, short IO, shutdown, bounds, lifetime and reuse")
    }
}
