import Synchronization

enum ResultCode: Equatable { case value(UInt64), error(UInt64) }
struct UserFrame { let x0, x1, x8: UInt64; var x2: UInt64 = 0 }
func kernel_identity() -> UInt64 { 0x1000000 }
func kernel_image_size() -> UInt64 { 0x1245678 }

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var n: UInt64 = 0
        for i in 0..<8 { n |= UInt64(self[offset + i]) << (8 * i) }
        return n
    }
    func equals(_ text: String) -> Bool {
        let bytes = text.utf8Span.span
        guard count == bytes.count else { return false }
        for i in 0..<count where self[i] != bytes[i] { return false }
        return true
    }
}
extension MutableSpan where Element == UInt8 {
    mutating func put(_ offset: Int, _ value: UInt64, width: Int = 8) {
        for i in 0..<width { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

enum UserSpace {
    static let memory = Mutex([UInt8](repeating: 0xaa, count: 4096))
    static func read<T>(_ address: UInt64, _ size: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard address > 0, address < 4096, size <= 4096 - address else { return nil }
        let data = memory.withLock { $0 }
        return body(data.span.extracting(Int(address)..<Int(address + size)))
    }
    static func write(_ address: UInt64, _ size: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard address > 0, address < 4096, size <= 4096 - address else { return false }
        var data = [UInt8](repeating: 0xaa, count: Int(size))
        var bytes = data.mutableSpan
        body(&bytes)
        memory.withLock { $0.replaceSubrange(Int(address)..<Int(address + size), with: data) }
        return true
    }
    static func string<T>(_ address: UInt64, limit: UInt64, tooLong: T?, _ body: (Span<UInt8>) -> T) -> T? {
        let data = memory.withLock { $0 }
        guard address > 0, address < data.count else { return nil }
        for i in Int(address)..<min(data.count, Int(address + limit)) where data[i] == 0 {
            return body(data.span.extracting(Int(address)..<i))
        }
        return tooLong
    }
}

@main
struct KernelModulesTests {
    static func main() {
        func call(_ n: UInt64, _ id: UInt64, address: UInt64 = 64) -> ResultCode {
            KernelModules.call(.init(x0: id, x1: address, x8: n))
        }
        func version(_ n: UInt64) {
            precondition(UserSpace.write(64, 4) { $0.put(0, n, width: 4) })
        }
        func word(_ i: Int, _ width: Int = 8) -> UInt64 {
            UserSpace.memory.withLock { $0[(64 + i)..<(64 + i + width)].reversed().reduce(0) { $0 << 8 | UInt64($1) } }
        }
        precondition(call(306, 0) == .error(14) && call(303, 64) == .error(63))
        let name = Array("/boot/kernel".utf8) + [0]
        UserSpace.memory.withLock { $0.replaceSubrange(1...name.count, with: name) }
        precondition(call(306, 1) == .value(1) && call(303, 1) == .error(2))
        precondition(call(307, 1) == .value(0) && call(307, .max) == .error(2))
        precondition(call(308, .max, address: 0) == .error(14))
        precondition(call(301, .max, address: 0) == .error(2))
        precondition(call(301, 1, address: 0) == .error(14))
        precondition(call(301, 1) == .error(22) && call(308, 1) == .error(22))
        version(56)
        precondition(call(301, 1) == .value(0) && word(36, 4) == 1 && word(40, 4) == 1)
        precondition(word(48) == 0 && word(56, 1) == 0xaa)
        version(1056)
        precondition(call(308, 1) == .value(0) && word(1056, 1) == 0xaa)
        version(2080)
        precondition(call(308, 1) == .value(0) && word(1040) == 0 && word(1048) == kernel_image_size())
        precondition(word(1036, 4) == 0 && word(2072) == 0 && word(2080, 1) == 0xaa)
        precondition(call(306, 64 + 1056) == .value(1))
        var id: UInt64 = 0
        repeat {
            guard case .value(let next) = call(300, id) else { preconditionFailure() }
            precondition(call(id == 0 ? 309 : 302, id == 0 ? 1 : id) == .value(next))
            if next == 0 { break }
            precondition(next > id)
            id = next
            version(1048)
            precondition(call(301, id) == .value(0))
            precondition(word(1032, 4) == id && word(1040) == 0 && call(303, 68) == .value(id))
        } while true
        #if !VIRTIO && !GRAPHICS
        precondition(id == 12 && call(301, 6) == .error(2))
        #endif
        print("Kernel and built-in module discovery tests passed")
    }
}
