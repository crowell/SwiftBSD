import Synchronization

enum ResultCode: Equatable { case value(UInt64), error(UInt64) }
struct UserFrame { var x0, x1, x2, x3: UInt64 }

enum UserSpace {
    static let memory = Mutex([UInt8](repeating: 0xee, count: 135_168))

    static func string<T>(_ address: UInt64, limit: UInt64, tooLong: T?,
                          _ body: (Span<UInt8>) -> T) -> T? {
        let buffer = memory.withLock { $0 }
        guard address > 0, address < buffer.count else { return nil }
        let extent = min(Int(limit), buffer.count - Int(address))
        let bytes = buffer.span.extracting(Int(address)..<(Int(address) + extent))
        for i in 0..<extent where bytes[i] == 0 { return body(bytes.extracting(0..<i)) }
        return extent == Int(limit) ? tooLong : nil
    }

    static func write(_ address: UInt64, _ length: UInt64,
                      _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        let size = memory.withLock { $0.count }
        guard address > 0, address < size, length <= size - Int(address) else { return false }
        var output = [UInt8](repeating: 0, count: Int(length))
        var span = output.mutableSpan
        body(&span)
        memory.withLock { $0.replaceSubrange(Int(address)..<Int(address + length), with: output) }
        return true
    }

    static func store(_ offset: Int, _ bytes: [UInt8]) {
        memory.withLock { $0.replaceSubrange(offset...(offset + bytes.count), with: bytes + [0]) }
    }

    static func load(_ range: Range<Int>) -> [UInt8] {
        memory.withLock { Array($0[range]) }
    }
}

@main
struct KernelEnvironmentTests {
    static func main() {
        var env = KernelEnvironment()
        func call(_ op: UInt64, _ address: UInt64 = 256, _ length: UInt64 = 129,
                  name: UInt64 = 1, uid: UInt64 = 0) -> ResultCode {
            env.call(.init(x0: op, x1: name, x2: address, x3: length), uid: uid)
        }
        precondition(call(3, .max, 1, name: .max) == .value(0))
        precondition(call(4, name: 0) == .error(2) && call(5, name: 0) == .error(2))
        precondition(call(1, 0, 0, name: 0, uid: 7) == .error(1))
        precondition(call(2, name: .max, uid: 7) == .error(1))
        precondition(call(0, name: 0) == .error(14) && call(1, name: 135_167) == .error(14))

        UserSpace.store(1, [97])
        UserSpace.store(256, [33, 0xff])
        precondition(call(0) == .error(2) && call(1, .max) == .error(14))
        precondition(call(1, 256, 2) == .error(63) && call(1, 256, 0) == .error(22))
        precondition(call(1, 256, .max) == .value(0))
        precondition(call(0, 0, 0) == .value(0) && call(0, .max, 1) == .error(14))
        precondition(call(0, 512, .max, uid: 5) == .value(3))
        precondition(UserSpace.load(512..<516) == [33, 0xff, 0, 0xee])
        UserSpace.store(1, [97, 97])
        UserSpace.store(256, [])
        precondition(call(0) == .error(2) && call(1) == .value(0))
        precondition(call(3, 0, 0) == .value(9) && call(3, .max, 1) == .error(14))
        precondition(call(3, 512, 7, name: 0, uid: 5) == .value(9))
        precondition(UserSpace.load(512..<520) == [97, 61, 33, 0xff, 0, 97, 97, 0xee])
        UserSpace.store(1, [97])
        precondition(call(1) == .value(0) && call(3, 512) == .value(0))
        precondition(UserSpace.load(512..<519) == [97, 61, 0, 97, 97, 61, 0])
        precondition(call(2) == .value(0) && call(2) == .error(2))
        UserSpace.store(1, [97, 97])
        precondition(call(0, 512) == .value(1) && call(2) == .value(0))

        func key(_ n: Int) {
            let prefix = Array(String(n).utf8)
            UserSpace.store(1, prefix + Array(repeating: 65, count: 128 - prefix.count))
        }
        UserSpace.store(256, Array(repeating: 86, count: 128))
        for i in 0..<512 {
            key(i)
            precondition(call(1) == .value(0))
        }
        key(512)
        precondition(call(1) == .error(28) && call(0) == .error(2))
        precondition(call(3, 512, 0) == .value(512 * 258))
        precondition(call(3, 512, 512 * 258) == .value(0))
        precondition(UserSpace.load(132606..<132609) == [86, 0, 0xee])
        key(0)
        precondition(call(1) == .value(0) && call(2) == .value(0))
        key(512)
        precondition(call(1) == .value(0))
        key(511)
        precondition(call(0, 512) == .value(129))
        print("kernel environment tests passed")
    }
}
