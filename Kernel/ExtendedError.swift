// FreeBSD 15.2 sys/sys/_uexterror.h and sys/kern/sys_generic.c.
// Each thread owns a registration. Only borrow the user buffer during
// copyin or copyout, in the address space of the thread returning to userland.
struct ExtendedError {
    private var address: UInt64?
    var deferredClear = false

    mutating func control(_ r: UserFrame) -> ResultCode {
        let flags = UInt32(truncatingIfNeeded: r.x1)
        guard flags <= 1 else { return .error(22) }
        switch UInt32(truncatingIfNeeded: r.x0) {
        case 1: // EXTERRCTL_ENABLE, EXTERRCTLF_FORCE
            if address != nil && flags == 0 { return .error(16) }
            address = nil
            guard let version = UserSpace.read(r.x2, 4, { bytes in
                var value: UInt32 = 0
                for i in 0..<4 { value |= UInt32(bytes[i]) << (8 * i) }
                return value
            }) else { return .error(14) }
            guard version == 0x1001_0002 else { return .error(22) }
            address = r.x2
        case 2: // EXTERRCTL_DISABLE
            guard address != nil else { return .error(22) }
            address = nil
        default: return .error(22) // EXTERRCTL_UD deliberately has no detail
        }
        return .value(0)
    }

    // libc maps category and line to FreeBSD source locations. Keep the
    // diagnostic IDs and argument order of releng/15.2 sys/vm/vm_mmap.c.
    private enum Detail {
        case unknownBits(UInt64)
        case protection(UInt64, UInt64)
        case zeroLength, misalignedFixed(UInt64)
        case negativeRead, negativeWrite

        var code: UInt64 {
            if case .protection = self { return 45 }
            return 22
        }

        func store(_ bytes: inout MutableSpan<UInt8>) {
            func set(_ category: UInt64, _ line: UInt64, _ format: String,
                     _ p1: UInt64 = 0, _ p2: UInt64 = 0) {
                bytes.put(0, code, width: 4)
                bytes.put(4, category, width: 4)
                bytes.put(8, line, width: 4)
                bytes.put(20, p1)
                bytes.put(28, p2)
                let text = format.utf8Span.span
                for i in 0..<min(text.count, 127) { bytes[68 + i] = text[i] }
            }
            switch self {
            case .unknownBits(let bits): set(1, 200, "unknown PROT bits %#jx", bits)
            case .protection(let prot, let maximum):
                set(1, 205, "prot %#jx is not subset of max_prot %#jx", prot, maximum)
            case .zeroLength: set(1, 239, "mapping with zero length")
            case .misalignedFixed(let address):
                set(1, 322, "fixed mapping at %#jx not page aligned %#jx", address, 4096)
            // sys/kern/sys_generic.c, kern_preadv and kern_pwritev.
            case .negativeRead: set(6, 337, "neg offset")
            case .negativeWrite: set(6, 539, "neg offset")
            }
        }
    }

    private static func mapping(_ r: UserFrame) -> Detail? {
        let bits = r.x2 & 0xffff_ffff
        if bits & ~0x70007 != 0 {
            return .unknownBits(UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: bits))))
        }
        let prot = bits & 7, maxProt = bits >> 16
        if maxProt != 0 && maxProt & prot != prot { return .protection(prot, maxProt) }
        if r.x1 == 0 { return .zeroLength }
        // FreeBSD checks MAP_FIXED alignment before looking up the fd.
        // The requested address and offset must have equal page offsets.
        if r.x3 & 0x10 != 0 {
            let address = r.x0 &- (r.x5 & 4095)
            if address & 4095 != 0 { return .misalignedFixed(address) }
        }
        return nil
    }

    static func mappingError(_ r: UserFrame) -> UInt64? { mapping(r)?.code }

    // On errors without extra information only clear ue.error. Successful
    // calls leave the previous message intact. Never overwrite ue.ver.
    mutating func report(_ r: UserFrame, code: UInt64) -> Bool {
        guard address != nil else { return true }
        let detail: Detail?
        switch r.x8 {
        case 477: detail = Self.mapping(r)
        case 475...476 where r.x3 > Int.max && r.x2 <= Int.max:
            detail = r.x8 == 475 ? .negativeRead : .negativeWrite
        default: detail = nil
        }
        return copyOut(detail?.code == code ? detail : nil)
    }

    mutating func clear() -> Bool {
        deferredClear = false
        return copyOut(nil)
    }

    private mutating func copyOut(_ detail: Detail?) -> Bool {
        guard let address else { return true }
        // sizeof(struct uexterror) == 200, offsetof(error) == 4.
        let ok = UserSpace.write(address + 4, detail == nil ? 4 : 196) { bytes in
            bytes.update(repeating: 0)
            detail?.store(&bytes)
        }
        if !ok { self.address = nil }
        return ok
    }
}
