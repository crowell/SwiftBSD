import Synchronization

enum ResultCode: Equatable { case value(UInt64), error(UInt64) }
struct UserFrame { var x0, x1, x2, x8: UInt64 }
enum UserSpace {
    static let data = Mutex([UInt8](repeating: 0, count: 1024))

    static func read<T>(_ address: UInt64, _ count: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard address > 0, address < 1024, count <= 1024 - address else { return nil }
        let buffer = data.withLock { $0 }
        return body(buffer.span.extracting(Int(address)..<Int(address + count)))
    }

    static func write(_ address: UInt64, _ count: UInt64,
                      _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard address > 0, address < 1024, count <= 1024 - address else { return false }
        var output = [UInt8](repeating: 0, count: Int(count))
        var bytes = output.mutableSpan
        body(&bytes)
        data.withLock { $0.replaceSubrange(Int(address)..<Int(address + count), with: output) }
        return true
    }
}

@main
struct CredentialTests {
    static func main() {
        var identity = Credentials(0)
        func call(_ n: UInt64, _ a: UInt64 = 0, _ b: UInt64 = 0, _ c: UInt64 = 0) -> ResultCode? {
            identity.call(.init(x0: a, x1: b, x2: c, x8: n))
        }

        precondition(call(24) == .value(0) && call(253) == .value(0))
        precondition(call(181, 10) == .value(0) && call(182, 9) == .value(0))
        precondition(call(47) == .value(10) && call(43) == .value(9))
        precondition(call(361, 20, 21, 22) == .value(0))
        precondition(UserSpace.data.withLock { Array($0[20...22]) } == [10, 9, 10])

        UserSpace.data.withLock { bytes in
            bytes[8] = 40
            bytes[12] = 21
            bytes[16] = 40
        }
        precondition(call(596, 3, 8) == .value(0))
        precondition(identity.groups.contains(9) && identity.groups.contains(21))
        precondition(call(596, 65, 8) == .error(22) && call(596, 64, 800) == .error(14))
        precondition(call(595) == .value(2) && call(79) == .value(3))
        precondition(call(595, 1, 8) == .error(22) && call(595, 2, .max) == .error(14))
        precondition(call(79, 3, 8) == .value(3))
        precondition(UserSpace.data.withLock { [$0[8], $0[12], $0[16]] } == [9, 21, 40])

        // The compatibility ABI takes the effective gid from the first
        // element. Reject -1 without replacing either set of groups.
        UserSpace.data.withLock { bytes in
            for i in 8..<12 { bytes[i] = 255 }
            bytes[12] = 7
        }
        precondition(call(80, 2, 8) == .error(22))
        precondition(call(43) == .value(9) && identity.groups.effective == 9)
        precondition(call(595) == .value(2) && !identity.groups.contains(7))
        precondition(identity.groups.contains(21) && identity.groups.contains(40))
        var legacy = identity
        UserSpace.data.withLock { $0[8] = 254 }
        precondition(legacy.call(.init(x0: 2, x1: 8, x2: 0, x8: 80)) == .value(0))
        precondition(legacy.groups.effective == 0xffff_fffe && legacy.groups.contains(7))

        var child = identity
        precondition(call(183, 11) == .value(0) && call(24) == .value(0))
        precondition(call(25) == .value(11) && call(183, 0) == .value(0))
        precondition(call(23, 1000) == .value(0))
        precondition(call(23, 0) == .error(1) && call(183, 0) == .error(1))
        precondition(call(181, 0) == .error(1) && call(596, 0) == .error(1))
        precondition(call(253) == .value(1))
        precondition(child.uid == 0 && child.groups.contains(21))
        child.onExec()
        precondition(child.savedGID == 9)
        print("Credential, group inheritance and privilege drop tests passed")
    }
}
