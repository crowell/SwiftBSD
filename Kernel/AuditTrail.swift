// FreeBSD bsm/audit.h and security/audit/audit_syscalls.c. The scheduler
// owns one trail. User-submitted BSM records are appended synchronously.
// There is no background worker or automatic kernel-event selection.
struct AuditTrail {
    private static let maximum: UInt64 = 32767
    private var file = Filesystem.KernelLog()
    private var active = false

    mutating func close() {
        active = false
        file.close()
    }

    mutating func call(_ r: UserFrame, process: borrowing Process) -> ResultCode {
        guard process.uid == 0 else { return .error(1) }
        switch r.x8 {
        case 445: // audit
            let size = r.x1 & 0xffff_ffff
            guard size > 0, size <= Self.maximum else { return .error(22) }
            return UserSpace.read(r.x0, size) { data -> ResultCode in
                // FreeBSD's bsm_rec_verify tests the first header token.
                switch data[0] {
                case 0x14, 0x15, 0x74, 0x79:
                    return !active || file.append(data) ? .value(0) : .error(5)
                default: return .error(22)
                }
            } ?? .error(14)
        case 453: // auditctl
            guard r.x0 != 0 else { return .error(22) }
            let result = file.open(r.x0, fs: process.fs, uid: process.uid, readWrite: false, audit: true)
            if case .value = result { active = true }
            return result
        default: return control(r.x0 & 0xffff_ffff, r.x1, r.x2 & 0xffff_ffff)
        }
    }

    private mutating func control(_ command: UInt64, _ address: UInt64, _ size: UInt64) -> ResultCode {
        switch command {
        case 2, 33, 20, 37: // old and current GETPOLICY, GETCOND
            guard size == 4 || size == 8 else { return .error(22) }
            let value: UInt64 = command == 2 || command == 33 || active ? 1 : 2
            return UserSpace.write(address, size) { $0.put(0, value, width: Int(size)) }
                ? .value(0) : .error(14)
        case 6, 35: // GETQCTRL, standard defaults and fixed record limit
            guard size == 20 || size == 40 else { return .error(22) }
            let width = Int(size / 5)
            return UserSpace.write(address, size) { data in
                data.put(0, 100, width: width)
                data.put(width, 10, width: width)
                data.put(width * 2, Self.maximum, width: width)
                data.put(width * 3, 0, width: width)
                data.put(width * 4, 20, width: width)
            } ? .value(0) : .error(14)
        case 21, 38: // SETCOND
            guard size == 4 || size == 8 else { return .error(22) }
            guard let state = UserSpace.read(address, size, { data -> UInt64 in
                var word: UInt64 = 0
                for i in 0..<data.count { word |= UInt64(data[i]) << (i * 8) }
                return word
            }) else { return .error(14) }
            if state == (size == 4 ? 0xffff_ffff : UInt64.max) { close() }
            if state == 1 { active = file.enabled }
            if state == 2 { active = false }
            return .value(0)
        default: return .error(22)
        }
    }
}
