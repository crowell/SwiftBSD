// FreeBSD 15.2 version 0 rights. The two high index bits are ABI tags,
// not permissions. Each descriptor owns its own masks even after dup.
struct Capability {
    private static let firstTag: UInt64 = 1 << 57
    private static let secondTag: UInt64 = 1 << 58
    private static let primary: UInt64 = (1 << 44) - 1
    private static let secondary: UInt64 = (1 << 25) - 1
    // The two ABI words carry 44 and 25 rights. Keep the tags at the
    // syscall boundary and store the masks in 10 bytes, aligned to four.
    private var firstLow = UInt32(truncatingIfNeeded: primary)
    private var second = UInt32(secondary)
    private var firstHigh = UInt16(primary >> 32)
    private var first: UInt64 {
        get { UInt64(firstLow) | (UInt64(firstHigh) << 32) }
        set {
            firstLow = UInt32(truncatingIfNeeded: newValue)
            firstHigh = UInt16(newValue >> 32)
        }
    }
    private var fcntls: UInt8 = 0x78
    // Zero means unrestricted. One means no ioctl. Other values index
    // immutable lists in a shared bank, so fork never copies a 2 KiB list.
    private var ioctls: UInt8 = 0

    // KERN_PROC_FILEDESC also exports these words. Pseudo descriptors
    // have no rights but still carry both ABI index tags.
    static func export(_ rights: Capability?, into out: inout MutableSpan<UInt8>, at offset: Int) {
        out.put(offset, (rights?.first ?? 0) | firstTag)
        out.put(offset + 8, UInt64(rights?.second ?? 0) | secondTag)
    }

    // pdfork and pdopenpid require explicit PD_PTRACE_CAP opt-in.
    mutating func removeTraceRight() { second &= ~(1 << 24) }

    // A write-only serial description can carry log output, but passing
    // it to a separate process cannot delegate terminal control. Intersect
    // with the original rights, including when the sender already limited it.
    mutating func limitConsoleOutput() {
        first &= 0x80102 // CAP_WRITE, CAP_FSYNC, CAP_FSTAT
        second = 0
        fcntls = 0
        ioctls = 1
    }

    var restricted: Bool {
        first != Self.primary || second != Self.secondary || ioctls != 0 || fcntls != 0x78
    }

    func allows(_ a: UInt64, _ b: UInt64 = 0) -> Bool {
        first & a == a && UInt64(second) & b == b
    }

    struct Lists {
        private struct List {
            var words = InlineArray<256, UInt64>(repeating: 0)
            var count = 0
            var references = 0
        }
        private var slots = InlineArray<64, List>(repeating: List())

        mutating func retain(_ rights: Capability) {
            if rights.ioctls > 1 { slots[Int(rights.ioctls) - 2].references += 1 }
        }

        mutating func release(_ rights: Capability) {
            if rights.ioctls > 1 {
                let i = Int(rights.ioctls) - 2
                precondition(slots[i].references > 0)
                slots[i].references -= 1
            }
        }

        func permits(_ rights: Capability, command: UInt64) -> Bool {
            if rights.ioctls < 2 { return rights.ioctls == 0 }
            let i = Int(rights.ioctls) - 2
            for j in 0..<slots[i].count where slots[i].words[j] == command { return true }
            return false
        }

        private static func word(_ bytes: Span<UInt8>, _ offset: Int) -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<8 { value |= UInt64(bytes[offset + i]) << (8 * i) }
            return value
        }

        // Validate the complete input before changing masks or references.
        mutating func call(_ r: UserFrame, valid: Bool, rights: inout Capability) -> ResultCode {
            switch r.x8 {
            case 515: // __cap_rights_get
                guard UInt32(truncatingIfNeeded: r.x0) == 0 else { return .error(22) }
                guard valid else { return .error(9) }
                return UserSpace.write(r.x2, 16) {
                    Capability.export(rights, into: &$0, at: 0)
                } ? .value(0) : .error(14)
            case 533:
                guard let version = UserSpace.read(r.x1, 8, { $0[7] >> 6 }) else { return .error(14) }
                guard version == 0 else { return .error(22) }
                guard let (a,b) = UserSpace.read(r.x1, 16, { (Self.word($0, 0), Self.word($0, 8)) })
                else { return .error(14) }
                guard a & ~Capability.primary == Capability.firstTag,
                      b & ~Capability.secondary == Capability.secondTag else { return .error(22) }
                guard valid else { return .error(9) }
                guard rights.allows(a & Capability.primary, b & Capability.secondary) else { return .error(93) }
                rights.first = a & Capability.primary
                rights.second = UInt32(b & Capability.secondary)
                if !rights.allows(0x8000) { rights.fcntls = 0 }
                if !rights.allows(0, 0x80) {
                    release(rights)
                    rights.ioctls = 1
                }
            case 534:
                guard r.x2 <= 256 else { return .error(22) }
                let n = Int(r.x2)
                var commands = InlineArray<256, UInt64>(repeating: 0)
                if n > 0 {
                    guard UserSpace.read(r.x1, r.x2 * 8, { bytes in
                        for j in 0..<n { commands[j] = Self.word(bytes, j * 8) }
                        return true
                    }) == true else { return .error(14) }
                }
                guard valid else { return .error(9) }
                if n == 0 {
                    release(rights)
                    rights.ioctls = 1
                    return .value(0)
                }
                if rights.ioctls != 0 {
                    guard rights.ioctls > 1, n <= slots[Int(rights.ioctls) - 2].count else { return .error(93) }
                    for j in 0..<n where !permits(rights, command: commands[j]) { return .error(93) }
                }
                for i in 0..<slots.count where slots[i].references == 0 ||
                        (i + 2 == rights.ioctls && slots[i].references == 1) {
                    release(rights)
                    slots[i] = List(words: commands, count: n, references: 1)
                    rights.ioctls = UInt8(i + 2)
                    return .value(0)
                }
                return .error(12)
            case 535:
                guard valid else { return .error(9) }
                if rights.ioctls == 0 { return .value(UInt64(Int64.max)) }
                if rights.ioctls == 1 { return .value(0) }
                let i = Int(rights.ioctls) - 2
                let count = UInt64(slots[i].count)
                let n = min(count, r.x2)
                if r.x1 != 0 && n != 0 && !UserSpace.write(r.x1, n * 8, { bytes in
                    for j in 0..<Int(n) { bytes.put(j * 8, slots[i].words[j]) }
                }) { return .error(14) }
                return .value(count)
            case 536:
                let mask = UInt32(truncatingIfNeeded: r.x1)
                guard mask & ~0x78 == 0 else { return .error(22) }
                guard valid else { return .error(9) }
                guard UInt8(mask) & ~rights.fcntls == 0 else { return .error(93) }
                rights.fcntls = UInt8(mask)
            case 537:
                guard valid else { return .error(9) }
                return UserSpace.write(r.x1, 4) { $0.put(0, UInt64(rights.fcntls), width: 4) } ? .value(0) : .error(14)
            default: return .error(22)
            }
            return .value(0)
        }
    }

    func fcntl(_ command: UInt64) -> Bool {
        switch command {
        case 3...6: return fcntls & (1 << command) != 0
        case 11...14: return allows(1 << 16)
        case 0, 1, 2, 10, 17...21, 23: return true
        case _ where Filesystem.isDup3Command(command): return true // preserves source rights
        default: return allows(0x8000)
        }
    }

    static func openMask(_ flags: UInt64) -> UInt64 {
        var bits: UInt64 = 0x400 // CAP_LOOKUP
        if flags & 0x40000 != 0 { bits |= 0x80 }
        else {
            if flags & 3 != 1 { bits |= 1 }
            if flags & 3 != 0 { bits |= flags & 0x408 == 0 ? 14 : 2 }
        }
        if flags & 0x200 != 0 { bits |= 0x40 }
        if flags & 0x400 != 0 { bits |= 0x200 }
        if flags & 0x1000080 != 0 { bits |= 0x100 }
        if flags & 0x30 != 0 { bits |= 0x10000 }
        return bits
    }
}

extension Filesystem {
    // Start with a strict subset of SYF_CAPENABLED from the target release.
    // Calls with an additional global-name or target argument need an
    // explicit rule. New kernel entry points stay denied until reviewed.
    private func permittedInMode(_ r: UserFrame, pid: UInt64) -> Bool {
        switch r.x8 {
        case 1...4, 6, 7, 17, 20, 23...25, 27, 29...32, 35, 39, 41, 43, 44, 47, 49, 53, 54, 60,
             65, 66, 73...75, 78, 81, 83, 86, 89, 90, 92, 93, 95, 105, 106, 116...118,
             120, 121, 123, 124, 126, 127, 131, 134, 135, 147, 165, 181...183, 192,
             194, 195, 203, 204, 206, 209, 232, 234...240, 244, 248, 250, 251, 253,
             255...257, 289, 290, 311, 312, 314...317, 321, 324, 325, 331...333, 335,
             340, 341, 343, 345, 346, 349, 350, 352, 354, 359...362, 371...373, 384...386,
             388, 392, 393, 416, 417, 421, 422, 429...433, 437, 442, 443, 454, 455,
             458...461, 463...466, 471, 474...478, 480, 489...492, 494...497, 499...503,
             515...520, 522, 523, 530, 531, 533...537, 541, 542, 545...547, 550...552,
             554, 556, 559, 560, 563, 568, 569, 573, 575, 577...581, 583...587, 589,
             591...595, 600...603, 605:
            return true
        case 28: // sendmsg: no explicit destination
            return UserSpace.read(r.x1, 8, { data in
                for i in 0..<8 where data[i] != 0 { return false }
                return true
            }) == true
        case 26: return UInt32(truncatingIfNeeded: r.x0) == 0 // PT_TRACE_ME
        case 37, 456: return UInt32(truncatingIfNeeded: r.x0) == pid
        case 97: return UInt32(truncatingIfNeeded: r.x0) == 2 // IPv4 only
        case 133: return r.x4 == 0
        case 472, 473: return UInt32(truncatingIfNeeded: r.x4) == 0
        case 202: // permit scalar OS/hardware identity queries, never process listings
            guard r.x4 == 0 else { return false }
            // CTLFLAG_CAPRD belongs to the kern.proc.nfds node. Its
            // handler validates the argument count and requires PID zero.
            if r.x1 >= 3 && r.x1 <= 24 {
                return UserSpace.read(r.x0, 12, { data in
                    let node: InlineArray<12, UInt8> = [1, 0, 0, 0, 14, 0, 0, 0, 43, 0, 0, 0]
                    for i in 0..<node.count where data[i] != node[i] { return false }
                    return true
                }) == true
            }
            guard r.x1 == 2 else { return false }
            return UserSpace.read(r.x0, 8, { data in
                var key: UInt64 = 0
                for i in 0..<8 { key |= UInt64(data[i]) << (i * 8) }
                if key & 0xffff_ffff == 6 { return true }
                guard key & 0xffff_ffff == 1 else { return false }
                switch key >> 32 {
                case 1...4, 8, 10, 14, 24, 65: return true // KERN_HOSTNAME (10) is CTLFLAG_CAPRD
                default: return false
                }
            }) == true
        case 571: return r.x0 == 1 // SHM_ANON
        default: return false
        }
    }

    // Called at the common entry point, after the indirect syscall
    // arguments are normalized, including operations handled by Scheduler.
    func capabilityDenial(_ r: UserFrame, pid: UInt64) -> ResultCode? {
        if capabilityMode && !permittedInMode(r, pid: pid) { return .error(94) }
        guard hasLimits else { return nil }
        func need(_ raw: UInt64, _ a: UInt64, _ b: UInt64 = 0) -> ResultCode? {
            guard let rights = capability(raw) else { return nil } // let operation report EBADF
            return rights.allows(a, b) ? nil : .error(93)
        }
        func at(_ fd: UInt64, _ path: UInt64, _ a: UInt64) -> ResultCode? {
            guard let rights = capability(fd), rights.restricted else { return nil }
            guard let first = UserSpace.read(path, 1, { $0[0] }) else { return .error(14) }
            if first == 47 && !capabilityMode { return nil }
            return rights.allows(first == 0 ? a : (a | 0x400)) ? nil : .error(93)
        }
        let fd = r.x0
        switch r.x8 {
        case 3, 27, 29, 120, 459, 554, 586: return need(fd, 1)
        case 4, 121, 460, 587: return need(fd, 2)
        case 28:
            guard let destination = UserSpace.read(r.x1, 8, { data in
                for i in 0..<8 where data[i] != 0 { return true }
                return false
            }) else { return .error(14) }
            return need(fd, destination ? (1 << 31) | 2 : 2)
        case 133: return need(fd, r.x4 == 0 ? 2 : (1 << 31) | 2)
        case 471: return need(fd, 1 << 36) // CAP_PEELOFF
        case 472, 473: return need(fd, UInt32(truncatingIfNeeded: r.x4) == 0 ? 2 : (1 << 31) | 2)
        case 474: return need(fd, 1)
        case 13: return need(fd, 0x800)
        case 30, 541: return need(fd, 1 << 29)
        case 31: return need(fd, 1 << 32)
        case 32: return need(fd, 1 << 33)
        case 35: return need(fd, 0x1000)
        case 54:
            if let rights = capability(fd), !permittedIoctl(rights, r.x1) { return .error(93) }
        case 92:
            if let rights = capability(fd), !rights.fcntl(r.x1) { return .error(93) }
        case 95, 550: return need(fd, 0x100)
        case 98: return need(fd, 1 << 31)
        case 104: return need(fd, 1 << 30)
        case 105: return need(fd, 1 << 37)
        case 106: return need(fd, 1 << 35)
        case 118: return need(fd, 1 << 34)
        case 123: return need(fd, 0x4000)
        case 124: return need(fd, 0x2000)
        case 131: return need(fd, 0x10000)
        case 134: return need(fd, 1 << 38)
        case 192: return need(fd, 0x20000)
        case 206, 546: return need(fd, 0x200000)
        case 289, 475: return need(fd, 13)
        case 290, 476: return need(fd, 14)
        case 349: return need(fd, 0, 1 << 18)
        case 350: return need(fd, 0, 1 << 19)
        case 352: return need(fd, 0, 1 << 17)
        case 354: return need(fd, 0, 1 << 16)
        case 371: return need(fd, 0, 1 << 15)
        case 372: return need(fd, 0, 1 << 13)
        case 373: return need(fd, 0, 1 << 12)
        case 386: return need(fd, 0, 1)
        case 388: return need(fd, 0, 2)
        case 393: return need(fd, 13) ?? need(r.x1, 2)
        case 401: return need(fd, 0, 8)
        case 402, 403, 441: return need(fd, 0, 16)
        case 407: return need(fd, 0, 4)
        case 437: return need(fd, 0, 1 << 14)
        case 458, 461: return need(fd, 0, 32)
        case 477:
            if r.x3 & 0x3000 != 0 { return nil }
            var mask: UInt64 = 16
            if r.x2 & 1 != 0 { mask |= 13 }
            if r.x2 & 2 != 0 && r.x3 & 1 != 0 { mask |= 14 }
            if r.x2 & 4 != 0 { mask |= 44 }
            // Until per-mapping maximum protections are available, do
            // not allow PROT_NONE to hide a missing read right or a
            // shared mapping to gain write access through mprotect.
            if let rights = capability(r.x4), rights.restricted {
                mask |= 13
                // Immutable images and read-only package mappings cannot
                // be promoted to shared writes by mprotect.
                var readOnly = immutableFile(r.x4)
                if let object = sharedMemory(UInt64(UInt32(truncatingIfNeeded: r.x4))),
                   !object.writable { readOnly = true }
                #if PACKAGES
                if let file = packageFile(r.x4), !file.writable { readOnly = true }
                #endif
                if r.x3 & 1 != 0 && !readOnly { mask |= 14 }
            }
            return need(r.x4, mask)
        case 478: return need(fd, r.x1 == 0 && r.x2 == 1 ? 4 : 12)
        case 480: return need(fd, 0x200)
        case 489, 552: return at(fd, r.x1, 0x80000)
        case 490: return at(fd, r.x1, 0x2000)
        case 491: return at(fd, r.x1, 0x4000)
        case 492: return need(fd, 0x80)
        case 494, 547: return at(fd, r.x1, 0x200000)
        case 495: return at(fd, r.x1, 1 << 41) ?? at(r.x2, r.x3, 1 << 22)
        case 496: return at(fd, r.x1, 1 << 23)
        case 497: return at(fd, r.x1, 1 << 24)
        case 499: return at(fd, r.x1, Capability.openMask(r.x2))
        case 500: return at(fd, r.x1, 0)
        case 501, 602: return at(fd, r.x1, 1 << 26) ?? at(r.x2, r.x3, 1 << 42)
        case 502: return at(r.x1, r.x2, 1 << 27)
        case 503, 568: return at(fd, r.x1, 1 << 28)
        case 519: return need(fd, 0, 1 << 11)
        case 520: return need(fd, 0, 1 << 9)
        case 530, 580: return need(fd, 14)
        case 538: return need(fd, (1 << 39) | 0x400) ?? need(r.x1, 1 << 30)
        case 539: return need(fd, (1 << 40) | 0x400) ?? need(r.x1, 1 << 31)
        case 540: return at(fd, r.x1, 0x1000)
        case 566: return at(r.x1, r.x2, 1 << 22)
        case 551: return need(fd, 0x80000)
        case 556: return need(fd, 0x100000)
        case 559: return at(fd, r.x1, 1 << 25)
        case 560:
            let event: UInt64 = r.x3 != 0 ? 64 : 0
            return need(fd, 0, event | (r.x1 != 0 ? (1 << 20) : 0))
        case 569: return need(fd, r.x1 == 0 ? 1 : 13) ?? need(r.x2, r.x3 == 0 ? 2 : 14)
        case 590: return need(fd, 1 << 43)
        case 593: return need(fd, 0, 1 << 21) ?? at(r.x1, r.x2, 0)
        case 594: return need(fd, 0, 1 << 22)
        case 601: return need(fd, 0, 1 << 10)
        case 604: return need(fd, 0, 1 << 23)
        default: break
        }
        return nil
    }
}
