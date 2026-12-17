// FreeBSD 15.2 MAC framework, with the GENERIC boot configuration.
// No label policy is loaded. Never accept a requested label transition
// or claim an element. The process getters can omit optional elements.
enum MACLabel {
    private enum Input {
        case invalid(UInt64)
        case request(UInt64, optionalOnly: Bool)
    }

    // sys/mac.h struct mac. Read the whole request before looking up an
    // fd or pid. The copyinstr limit includes the terminating NUL. A buffer
    // may straddle pages even when the actual string fits on the first.
    private static func copyIn(_ address: UInt64) -> Input {
        guard let (length, buffer) = UserSpace.read(address, 16, { bytes in
            var size: UInt64 = 0, pointer: UInt64 = 0
            for i in 0..<8 {
                size |= UInt64(bytes[i]) << (8 * i)
                pointer |= UInt64(bytes[i + 8]) << (8 * i)
            }
            return (size, pointer)
        }) else { return .invalid(14) }
        guard length > 1, length <= 8192 else { return .invalid(22) }
        return UserSpace.string(buffer, limit: length, tooLong: Input.invalid(63)) { text in
            // MAC_POLICY_EXTERNALIZE splits at every comma, including
            // empty fields. Only names starting with '?' may be absent.
            var optional = !text.isEmpty && text[0] == 63
            for i in 0..<text.count where text[i] == 44 {
                if i + 1 == text.count || text[i + 1] != 63 { optional = false; break }
            }
            return Input.request(buffer, optionalOnly: optional)
        } ?? .invalid(14)
    }

    // mac_set_proc_prepare rejects unlabeled credentials after copyin.
    // setcred must make no changes to UID or groups in that case.
    static func relabel(_ address: UInt64) -> ResultCode {
        if case .invalid(let error) = copyIn(address) { return .error(error) }
        return .error(22)
    }

    static func call(_ r: UserFrame, descriptor: (UInt64) -> Bool,
                     visible: (UInt64) -> Bool) -> ResultCode {
        switch r.x8 {
        case 387, 389, 410, 411:
            // kern___mac_{get,set}_path checks MPC_OBJECT_VNODE before
            // touching either pointer, including for a missing path.
            return .error(22)
        case 394:
            // The target policy name is copied in even when the registry
            // is empty. No policy owns the opaque call argument.
            return UserSpace.string(r.x0, limit: 32, tooLong: ResultCode.error(63)) {
                _ in ResultCode.error(78)
            } ?? .error(14)
        case 385: return relabel(r.x0)
        case 384, 386, 388, 409: break
        default: return .error(78)
        }
        switch copyIn(r.x8 == 384 ? r.x0 : r.x1) {
        case .invalid(let error): return .error(error)
        case .request(let buffer, let optional):
            let target = r.x0 & 0xffff_ffff
            if r.x8 == 386 || r.x8 == 388 {
                // A bad fd has precedence over checking the object mask.
                return .error(descriptor(target) ? 22 : 9)
            }
            if r.x8 == 409 && !visible(target) { return .error(3) }
            guard optional else { return .error(22) }
            // Externalizing no matching optional elements copies exactly
            // the empty string. Leave bytes beyond its terminator intact.
            return UserSpace.write(buffer, 1) { $0[0] = 0 } ? .value(0) : .error(14)
        }
    }
}
