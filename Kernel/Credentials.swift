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
    private struct Identity: Equatable {
        private static let unchanged: UInt64 = 0xffff_ffff
        var real, effective, saved: UInt64
        init(_ id: UInt64) { real = id; effective = id; saved = id }

        mutating func set(_ value: UInt64, effectiveOnly: Bool, privileged: Bool) -> Bool {
            // Only setuid/setgid grant the BSD setuid(geteuid()) exception.
            guard value != Self.unchanged, privileged || value == real || value == saved ||
                  (!effectiveOnly && value == effective) else { return false }
            if !effectiveOnly && (privileged || value == effective) {
                real = value
                saved = value
            }
            effective = value
            return true
        }

        // FreeBSD 15.2 kern_prot.c. A nil third argument selects setre*'s
        // implicit saved-ID rule. Explicit -1 in setres* leaves that ID alone.
        mutating func replace(_ r: UInt64, _ e: UInt64, _ s: UInt64?, privileged: Bool) -> Bool {
            func permitted(_ value: UInt64) -> Bool {
                value == Self.unchanged || value == real || value == saved || value == effective
            }
            // Validate the whole request against the original credentials.
            if !privileged {
                guard permitted(e) else { return false }
                if let s {
                    guard permitted(r), permitted(s) else { return false }
                } else if r != Self.unchanged && r != real && r != saved {
                    return false
                }
            }
            if r != Self.unchanged { real = r }
            if e != Self.unchanged { effective = e }
            if let s {
                if s != Self.unchanged { saved = s }
            } else if r != Self.unchanged || effective != real {
                saved = effective
            }
            return true
        }

        func report(_ r: UserFrame) -> ResultCode {
            func put(_ address: UInt64, _ value: UInt64) -> Bool {
                address == 0 || UserSpace.write(address, 4) { bytes in
                    for i in 0..<4 { bytes[i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
                }
            }
            // Both getres* calls attempt every non-null copyout on error.
            let a = put(r.x0, real), b = put(r.x1, effective), c = put(r.x2, saved)
            return a && b && c ? .value(0) : .error(14)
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

    // Cross-process p_candebug for one prison without MAC or ptrace.
    // A descriptor acquired before a credential change is not sufficient.
    // Callers allow the current process separately, as FreeBSD does.
    func canDebug(_ target: borrowing Credentials) -> Bool {
        if uid == 0 { return true }
        guard !target.changed, uid == target.uid, uid == target.realUID, uid == target.savedUID,
              groups.contains(target.groups.effective), groups.contains(target.realGID),
              groups.contains(target.savedGID) else { return false }
        return target.groups.withSupplementary { list in
            for gid in list where !groups.contains(UInt64(gid)) { return false }
            return true
        }
    }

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
        let oldUser = user, oldGroup = group
        let root = uid == 0
        switch r.x8 {
        case 24: return .value(user.real)
        case 25: return .value(user.effective)
        case 43: return .value(group.effective)
        case 47: return .value(group.real)
        case 253: return .value(changed ? 1 : 0)
        case 360: return user.report(r)
        case 361: return group.report(r)
        case 23, 183:
            guard user.set(arg, effectiveOnly: r.x8 == 183, privileged: root) else { return .error(1) }
        case 181, 182:
            guard group.set(arg, effectiveOnly: r.x8 == 182, privileged: root) else { return .error(1) }
        case 126, 311: // setreuid, setresuid
            let saved = r.x8 == 311 ? r.x2 & 0xffff_ffff : nil
            guard user.replace(arg, r.x1 & 0xffff_ffff, saved, privileged: root) else { return .error(1) }
        case 127, 312: // setregid, setresgid
            let saved = r.x8 == 312 ? r.x2 & 0xffff_ffff : nil
            guard group.replace(arg, r.x1 & 0xffff_ffff, saved, privileged: root) else { return .error(1) }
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
            changed = true // kern_setgroups always calls setsugid, even for an identical list.
        default: return nil
        }
        groups.effective = group.effective
        if user != oldUser || group != oldGroup { changed = true }
        return .value(0)
    }
}
