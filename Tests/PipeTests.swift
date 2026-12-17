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
        let (a, b) = Pipes.allocate()!
        precondition(Pipes.read(a, 0, 1) == .error(35))
        precondition(Pipes.write(a, .max, 1) == .error(14))
        precondition(Pipes.count(b) == 0)
        precondition(Pipes.write(a, 0, 16383) == .value(16383))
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
        Pipes.release(b)
        precondition(Pipes.write(a, 0, 1) == .error(32))
        precondition(Pipes.read(a, 0, 1) == .value(0))
        var others = [(Int, Int)]()
        for _ in 0..<3 { others.append(Pipes.allocate()!) }
        precondition(Pipes.allocate() == nil)
        Pipes.release(a)
        let (x, y) = Pipes.allocate()!
        precondition(Pipes.count(x) == 0 && Pipes.count(y) == 0)
        for (i, j) in others + [(x, y)] { Pipes.release(i); Pipes.release(j) }
        print("PASS bidirectional pipe queues, short IO, bounds, lifetime and reuse")
    }
}
