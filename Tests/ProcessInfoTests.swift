import Synchronization

struct UserFrame {
    var x0: UInt64 = 8, x1: UInt64 = 3, x2: UInt64 = 0, x3: UInt64 = 32
    var x4: UInt64 = 0, x8: UInt64 = 202
}
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }

extension Span where Element == UInt8 {
    func littleWord(at index: Int) -> UInt64 {
        var n: UInt64 = 0
        for i in 0..<8 { n |= UInt64(self[index + i]) << (i * 8) }
        return n
    }
}
extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at index: Int) {
        for i in 0..<8 { self[index + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
}

// One host-side guest page, with address zero and out-of-bounds spans invalid.
enum UserSpace {
    private static let page = Mutex([UInt8](repeating: 0xaa, count: 4096))
    static func read<T>(_ va: UInt64, _ n: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard va > 0, va < 4096, n <= 4096 - va else { return nil }
        let copy = page.withLock { $0 }
        return body(copy.span.extracting(Int(va)..<Int(va + n)))
    }
    static func write(_ va: UInt64, _ n: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard va > 0, va < 4096, n <= 4096 - va else { return false }
        page.withLock { memory in
            let range = Int(va)..<Int(va + n)
            var part = Array(memory[range])
            var span = part.mutableSpan
            body(&span)
            memory.replaceSubrange(range, with: part)
        }
        return true
    }
    static func word(_ va: UInt64) -> UInt64 { read(va, 8) { $0.littleWord(at: 0) }! }
    static func put(_ va: UInt64, _ n: UInt64) {
        precondition(write(va, 8) { $0.storeWord(n, at: 0) })
    }
}

@main
struct ProcessInfoTests {
    static func main() {
        var info = ProcessInfo()
        info.rename(Array("/sbin/init".utf8).span)
        info.pushParent(pid: 1, ppid: 0, uid: 0, group: 0, session: 0)
        info.rename(Array("/bin/sh".utf8).span)
        info.pushParent(pid: 2, ppid: 1, uid: 1000, group: 2, session: 2, tty: (34, 2))
        info.rename(Array("/bin/ps".utf8).span)
        var request = UserFrame()
        func query(_ selector: UInt64 = 8, _ argument: UInt64? = nil) -> ResultCode? {
            request.x1 = argument == nil ? 3 : 4
            UserSpace.put(16, selector | (argument ?? 0) << 32)
            return info.call(request, pid: 3, ppid: 2, uid: 1000, group: 2, session: 2, tty: (34, 2))
        }
        func name(_ row: UInt64) -> String {
            UserSpace.read(64 + row * 1088 + 447, 20) { bytes in
                var result: [UInt8] = []
                for i in 0..<20 {
                    if bytes[i] == 0 { break }
                    result.append(bytes[i])
                }
                return String(decoding: result, as: UTF8.self)
            }!
        }

        precondition(query() == nil) // unrelated MIB
        UserSpace.put(8, 14 << 32 | 1)
        precondition(query() == .value(0) && UserSpace.word(32) == 3 * 1088)
        request.x2 = 64
        precondition(query() == .value(0))
        precondition(name(0) == "init" && name(1) == "sh" && name(2) == "ps")
        precondition(UserSpace.word(64) == 1088 && UserSpace.word(72) == 0)
        precondition(UserSpace.word(64 + 1088 + 72) == (1 << 32 | 2))
        precondition(UserSpace.word(64 + 2 * 1088 + 72) == (2 << 32 | 3))
        precondition(UserSpace.word(64 + 1088 + 168) == (1000 << 32 | 1000))
        precondition(UserSpace.word(64 + 560) == .max) // init has no controlling tty
        precondition(UserSpace.word(64 + 1088 + 80) == (2 << 32 | 2))
        precondition(UserSpace.word(64 + 1088 + 88) == (2 << 32 | 2))
        precondition(UserSpace.word(64 + 1088 + 100) == 34)
        precondition(UserSpace.word(64 + 1088 + 368) == 0x10000002)
        precondition(UserSpace.word(64 + 1088 + 376) == 3)
        precondition(UserSpace.word(64 + 2 * 1088 + 376) == 1)
        precondition(UserSpace.word(64 + 2 * 1088 + 560) == 34)
        precondition(UserSpace.word(64 + 1088 + 388) & 255 == 3)
        precondition(UserSpace.word(64 + 2 * 1088 + 388) & 255 == 2)
        precondition(UserSpace.word(64 + 2 * 1088 + 596) == (3 << 32 | 1))
        precondition(UserSpace.word(64 + 3 * 1088) == 0xaaaa_aaaa_aaaa_aaaa)
        precondition(query(2, 2) == .value(0) && UserSpace.word(32) == 2176)
        precondition(query(3, 2) == .value(0) && UserSpace.word(32) == 2176)
        precondition(query(4, 34) == .value(0) && UserSpace.word(32) == 2176)
        for selector: UInt64 in [5, 6, 10, 11, 5 | 16] {
            precondition(query(selector, 1000) == .value(0) && UserSpace.word(32) == 2176)
        }
        precondition(name(0) == "sh" && name(1) == "ps")
        precondition(query(1, 2) == .value(0) && UserSpace.word(32) == 1088)
        precondition(name(0) == "sh")
        precondition(query(1, 4) == .error(3))
        precondition(query(1) == .error(22))
        precondition(query(7, 2) == .error(2))
        precondition(query(4) == .error(22))
        precondition(query(4, 35) == .value(0) && UserSpace.word(32) == 0)
        precondition(query(2, 9) == .value(0) && UserSpace.word(32) == 0)

        info.rename(Array("/bin/abcdefghijklmnopqrstuv".utf8).span)
        UserSpace.put(32, 1088)
        precondition(query(1, 3) == .value(0) && name(0) == "abcdefghijklmnopqrs")
        UserSpace.put(32, 449)
        UserSpace.put(64 + 449, .max)
        precondition(query(0) == .error(12) && UserSpace.word(32) == 449)
        precondition(UserSpace.word(64 + 449) == .max)
        request.x2 = 4095
        precondition(query() == .error(14))
        request.x4 = 8
        precondition(query() == .error(1))
        request.x4 = 0
        request.x0 = .max
        precondition(query() == .error(14))
        print("Process sysctl tests passed")
    }
}
