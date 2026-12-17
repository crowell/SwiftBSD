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

    static func string<T>(_ address: UInt64, limit: UInt64, tooLong: T?,
                          _ body: (Span<UInt8>) -> T) -> T? {
        guard address > 0, address < 1024 else { return nil }
        let buffer = data.withLock { $0 }
        let start = Int(address)
        let end = min(start + Int(limit), buffer.count)
        guard let nul = buffer[start..<end].firstIndex(of: 0) else {
            return end - start == limit ? tooLong : nil
        }
        return body(buffer.span.extracting(start..<nul))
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
    static func savedIDs(group: Bool) {
        let re: UInt64 = group ? 127 : 126, res: UInt64 = group ? 312 : 311
        let set: UInt64 = group ? 181 : 23, effective: UInt64 = group ? 182 : 183
        let keep: UInt64 = .max
        var id = Credentials(0)
        func call(_ n: UInt64, _ a: UInt64 = 0, _ b: UInt64 = 0, _ c: UInt64 = 0) -> ResultCode? {
            id.call(.init(x0: a, x1: b, x2: c, x8: n))
        }
        func check(_ real: UInt64, _ current: UInt64, _ saved: UInt64) {
            precondition(call(group ? 47 : 24) == .value(real))
            precondition(call(group ? 43 : 25) == .value(current))
            precondition((group ? id.savedGID : id.savedUID) == saved)
            if group {
                precondition(id.groups.effective == current)
                precondition(id.groups.withSupplementary { $0.count == 1 && $0[0] == 0 })
            }
        }

        // Equal IDs leave issetugid clear. Only the low 32 bits participate.
        precondition(call(re, keep, 0) == .value(0) && call(set, 0) == .value(0))
        precondition(call(res, keep, keep, 0xffff_ffff) == .value(0) && call(253) == .value(0))
        precondition(call(res, 0x1_0000_000a, 11, 12) == .value(0))
        if group { precondition(call(23, 1000) == .value(0)) }
        check(10, 11, 12)
        precondition(call(253) == .value(1))
        let original = id
        // An effective ID alone isn't enough for sete* or setre*'s real ID.
        precondition(call(effective, 11) == .error(1) && call(re, 11, 12) == .error(1))
        precondition(call(re, 12, 0) == .error(1) && call(res, 11, 12, 0) == .error(1))
        check(10, 11, 12)
        precondition(call(res, 11, 12, 10) == .value(0))
        check(11, 12, 10)
        precondition(call(re, keep, keep) == .value(0))
        check(11, 12, 12)

        id = original
        precondition(call(re, keep, 10) == .value(0))
        check(10, 10, 12)
        precondition(call(re, 10, keep) == .value(0))
        check(10, 10, 10)
        precondition(call(effective, 12) == .error(1))
        id.onExec()
        precondition(call(253) == .value(0))

        id = original
        precondition(call(re, 12, 10) == .value(0))
        check(12, 10, 10)
        id = original
        precondition(call(set, 12) == .value(0))
        check(10, 12, 12)
        precondition(call(set, 12) == .value(0))
        check(12, 12, 12)
        id = original
        id.onExec()
        check(10, 11, 11)
        precondition(call(253) == .value(1))
        precondition(call(group ? 361 : 360, .max, 64, 68) == .error(14))
        precondition(UserSpace.data.withLock { $0[64] == 11 && $0[68] == 11 })
    }

    static func setCredentials() {
        var cred = Credentials(0)
        func set(_ flags: UInt64, address: UInt64 = 256, size: UInt64 = 48) -> ResultCode? {
            cred.call(.init(x0: flags, x1: address, x2: size, x8: 591))
        }
        func put(_ offset: Int, _ value: UInt32) {
            UserSpace.data.withLock { data in
                for i in 0..<4 { data[256 + offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
            }
        }
        for i in 0..<6 { put(4 * i, UInt32(21 + i)) }
        put(28, 3)
        put(32, 512)
        put(256, 71)
        put(260, 62)
        put(264, 71)
        precondition(set(0xff, address: 0) == .error(14))
        precondition(set(0x7f, size: 47) == .error(22))
        precondition(set(0x100) == .error(22))
        precondition(set(0xff) == .error(14)) // NULL MAC label
        put(40, 544)
        put(288, 2)
        put(296, 576)
        precondition(set(0xff) == .error(22)) // no policy accepts this label
        put(320, 0x4141)
        precondition(set(0xff) == .error(63)) // missing terminator
        precondition(cred.uid == 0 && !cred.groups.contains(71))
        put(28, 65)
        precondition(set(0x7f) == .error(22))
        put(28, 3)
        put(36, 1)
        precondition(set(0x7f) == .error(14))
        put(36, 0)
        put(12, .max)
        precondition(set(0x7f) == .error(22))
        precondition(cred.uid == 0 && cred.groups.effective == 0 && cred.groups.contains(0))
        precondition(!cred.groups.contains(71))
        put(12, 24)
        precondition(set(0x7f) == .value(0))
        precondition(cred.uid == 21 && cred.realUID == 22 && cred.savedUID == 23)
        precondition(cred.groups.effective == 24 && cred.realGID == 25 && cred.savedGID == 26)
        precondition(cred.groups.withSupplementary { $0.count == 2 && $0[0] == 62 && $0[1] == 71 })
        put(28, 0)
        precondition(set(0x40) == .error(1) && cred.groups.count == 2)
        cred = Credentials(0)
        precondition(set(0x40) == .value(0) && cred.groups.count == 0)
        precondition(cred.call(.init(x0: 0, x1: 0, x2: 0, x8: 253)) == .value(1))
    }

    private static func auditIdentity() {
        var cred = Credentials(0)
        func call(_ n: UInt64, _ address: UInt64 = 640, _ length: UInt64 = 48) -> ResultCode? {
            cred.call(.init(x0: address, x1: length, x2: 0, x8: n))
        }
        func get(_ offset: Int) -> UInt8 { UserSpace.data.withLock { $0[640 + offset] } }
        precondition(call(451) == .value(0))
        for i in 0..<48 { precondition(get(i) == (i < 4 ? 255 : i == 16 ? 4 : 0)) }
        precondition(call(451, 0, 47) == .error(84))
        precondition(call(451, 977, 48) == .error(14))
        precondition(call(452, 977, 0) == .error(14))
        precondition(call(449, 1001) == .error(14) && call(450, 1001) == .error(14))
        precondition(call(447, 1021) == .error(14) && call(448, 1021) == .error(14))
        UserSpace.data.withLock {
            $0[640] = 56
            $0[656] = 16
            $0[657] = 1
            $0[687] = 99
        }
        precondition(call(452) == .error(22))
        UserSpace.data.withLock { $0[657] = 0 }
        precondition(call(452, 640, 1) == .value(0))
        precondition(call(449) == .error(7) && call(253) == .value(0))
        let parent = cred
        UserSpace.data.withLock { $0[640] = 12 }
        precondition(call(448) == .value(0))
        cred.onExec()
        precondition(call(451) == .value(0) && get(0) == 12 && get(47) == 99)
        precondition(call(23, 1001) == .value(0))
        precondition(call(451, 0, 47) == .error(84))
        precondition(call(447, 0) == .error(1) && call(448, 0) == .error(14))
        for n: UInt64 in 447...452 { precondition(call(n) == .error(1)) }
        cred = parent
        precondition(call(451) == .value(0) && get(0) == 56 && get(47) == 99)
        precondition(call(450) == .value(0))
        precondition(call(451) == .value(0) && get(16) == 4 && get(20) == 16 && get(47) == 0)
    }

    static func main() {
        auditIdentity()
        setCredentials()
        savedIDs(group: false)
        savedIDs(group: true)

        // Debug permission is checked against all target credentials,
        // including supplementary groups and privilege changes since exec.
        let caller = Credentials(1001)
        var target = Credentials(0)
        precondition(!caller.canDebug(target))
        precondition(target.call(.init(x0: 1001, x1: 0, x2: 0, x8: 181)) == .value(0))
        var extra = target
        precondition(target.call(.init(x0: 0, x1: 0, x2: 0, x8: 596)) == .value(0))
        precondition(target.call(.init(x0: 1001, x1: 0, x2: 0, x8: 23)) == .value(0))
        precondition(!caller.canDebug(target) && Credentials(0).canDebug(target))
        target.onExec()
        precondition(caller.canDebug(target))
        precondition(extra.call(.init(x0: 1001, x1: 0, x2: 0, x8: 23)) == .value(0))
        extra.onExec()
        precondition(!caller.canDebug(extra))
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
