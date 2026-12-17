// FreeBSD 15 separates the effective group from the supplementary array.
// Older getgroups/setgroups variants include it at index zero.
struct GroupSet {
    var effective: UInt64
    private(set) var count = 0
    private var other = InlineArray<64, UInt32>(repeating: 0)

    init(_ gid: UInt64) { effective = gid }

    func withSupplementary<T>(_ body: (Span<UInt32>) -> T) -> T {
        body(other.span.extracting(0..<count))
    }

    func contains(_ gid: UInt64) -> Bool {
        if gid == effective { return true }
        for i in 0..<count where other[i] == gid { return true }
        return false
    }

    mutating func insert(_ gid: UInt32) {
        var i = 0
        while i < count && other[i] < gid { i += 1 }
        if i < count && other[i] == gid { return }
        var j = count
        while j > i { other[j] = other[j - 1]; j -= 1 }
        other[i] = gid
        count += 1
    }

    func copyout(_ address: UInt64, capacity: Int, legacy: Bool) -> ResultCode {
        let first = legacy ? 1 : 0
        let n = first + count
        if capacity == 0 || n == 0 { return .value(UInt64(n)) }
        guard capacity >= n else { return .error(22) }
        return UserSpace.write(address, UInt64(4 * n)) { bytes in
            for i in 0..<n {
                let group = i < first ? effective : UInt64(other[i - first])
                for j in 0..<4 { bytes[i * 4 + j] = UInt8(truncatingIfNeeded: group >> (8 * j)) }
            }
        } ? .value(UInt64(n)) : .error(14)
    }
}

struct Credentials {
    private struct Identity {
        var real, effective, saved: UInt64
        init(_ id: UInt64) { real = id; effective = id; saved = id }

        mutating func set(_ value: UInt64, effectiveOnly: Bool, privileged: Bool) -> Bool {
            if value == 0xffff_ffff { return false }
            guard privileged || value == real || value == saved || value == effective else { return false }
            if !effectiveOnly && (privileged || value == effective) {
                real = value
                saved = value
            }
            effective = value
            return true
        }

        func report(_ r: UserFrame) -> ResultCode {
            func put(_ address: UInt64, _ value: UInt64) -> Bool {
                address == 0 || UserSpace.write(address, 4) { bytes in
                    for i in 0..<4 { bytes[i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
                }
            }
            guard put(r.x0, real), put(r.x1, effective), put(r.x2, saved) else { return .error(14) }
            return .value(0)
        }
    }

    private var user, group: Identity
    private var changed = false
    private(set) var groups: GroupSet
    var uid: UInt64 { user.effective }
    var realUID: UInt64 { user.real }
    var savedUID: UInt64 { user.saved }
    var realGID: UInt64 { group.real }
    var savedGID: UInt64 { group.saved }

    init(_ id: UInt64) {
        user = Identity(id)
        group = Identity(id)
        groups = GroupSet(id)
        groups.insert(UInt32(id))
    }

    mutating func onExec() {
        user.saved = user.effective
        group.saved = group.effective
        changed = user.real != user.effective || group.real != group.effective
    }

    mutating func call(_ r: UserFrame) -> ResultCode? {
        let arg = r.x0 & 0xffff_ffff
        switch r.x8 {
        case 24: return .value(user.real)
        case 25: return .value(user.effective)
        case 43: return .value(group.effective)
        case 47: return .value(group.real)
        case 253: return .value(changed ? 1 : 0)
        case 360: return user.report(r)
        case 361: return group.report(r)
        case 23, 183:
            let root = uid == 0
            guard user.set(arg, effectiveOnly: r.x8 == 183, privileged: root) else { return .error(1) }
        case 181, 182:
            guard group.set(arg, effectiveOnly: r.x8 == 182, privileged: uid == 0) else { return .error(1) }
            groups.effective = group.effective
        case 79, 595:
            guard arg <= Int32.max else { return .error(22) }
            return groups.copyout(r.x1, capacity: Int(arg), legacy: r.x8 == 79)
        case 80, 596:
            guard uid == 0 else { return .error(1) }
            let first = r.x8 == 80 && arg > 0 ? 1 : 0
            guard arg <= 64 + first else { return .error(22) }
            var next = GroupSet(group.effective)
            if arg != 0 {
                guard UserSpace.read(r.x1, 4 * arg, { bytes in
                    for i in 0..<Int(arg) {
                        var gid: UInt32 = 0
                        for j in 0..<4 { gid |= UInt32(bytes[4 * i + j]) << (8 * j) }
                        if i < first { next.effective = UInt64(gid) }
                        else { next.insert(gid) }
                    }
                    return true
                }) == true else { return .error(14) }
            }
            // Legacy setgroups also chooses the owner group of newly created
            // files. As with setegid, never install the chown sentinel.
            guard next.effective < UInt32.max else { return .error(22) }
            groups = next
            group.effective = next.effective
        default: return nil
        }
        changed = true
        return .value(0)
    }
}
