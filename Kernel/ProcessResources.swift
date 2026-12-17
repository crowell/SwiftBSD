// Value state inherited across fork and preserved through exec. FreeBSD 15.2
// sys/resource.h uses signed 64-bit rlim_t and 32-bit priority arguments.
struct ProcessResources {
    private struct Limit {
        var current: UInt64
        var maximum: UInt64
        init(_ ceiling: UInt64) {
            current = ceiling
            maximum = ceiling
        }
    }

    private var processes = Limit(ProcessCapacity.count)
    #if XFCE
    private var descriptors = Limit(64)
    #else
    private var descriptors = Limit(19)
    #endif
    private(set) var nice: Int32 = 0
    private(set) var loginClass = InlineArray<33, UInt8>(repeating: 0) // MAXLOGNAME
    private var classLength = 0

    init() {
        let name = "default".utf8Span.span
        for i in 0..<name.count { loginClass[i] = name[i] }
        classLength = name.count
    }

    var processLimit: UInt64 { processes.current }
    var descriptorLimit: Int { Int(descriptors.current) }
    var sliceBudget: Int { 32 - Int(nice) }

    private mutating func priority(_ r: UserFrame, pid: UInt64, uid: UInt64) -> ResultCode {
        let which = r.x0 & 0xffff_ffff
        let who = r.x1 & 0xffff_ffff
        guard which <= 2 else { return .error(22) }
        guard which == 0 else { return .error(45) } // no group or UID-wide operations
        guard who == 0 || who == pid else { return .error(who > ProcessCapacity.count ? 3 : 45) }
        if r.x8 == 100 { return .value(UInt64(bitPattern: Int64(nice))) }
        let value = min(20, max(-20, Int32(truncatingIfNeeded: r.x2)))
        guard uid == 0 || value >= nice else { return .error(13) } // EACCES
        nice = value
        return .value(0)
    }

    private mutating func setClass(_ address: UInt64) -> ResultCode {
        var name = InlineArray<33, UInt8>(repeating: 0)
        for i in 0..<name.count {
            let (va, overflow) = address.addingReportingOverflow(UInt64(i))
            guard !overflow, let byte = UserSpace.read(va, 1, { $0[0] }) else { return .error(14) }
            if byte == 0 {
                guard i > 0 else { return .error(22) }
                loginClass = name
                classLength = i
                return .value(0)
            }
            name[i] = byte
        }
        return .error(63) // ENAMETOOLONG
    }

    // The remaining resources are fixed by the kernel's actual capacities.
    // A request above the machine ceiling is clamped. Reject a new lower
    // limit unless there is an enforcement point for it.
    private static func ceiling(_ resource: UInt64) -> UInt64? {
        switch resource {
        case 0: return UInt64(Int64.max) // no CPU-time cap
        #if XFCE
        case 1: return 131072
        case 5, 10: return 256 << 20
        case 8: return 64
        case 15: return 128 * 16384
        #else
        case 1: return 65536            // largest writable /tmp file
        case 5, 10: return 128 << 20    // resident and virtual address space
        case 8: return 19               // per-process descriptor table
        case 15: return 8 * 16384       // pipe queues
        #endif
        case 2: return 32 << 20
        case 3: return 2 << 20
        case 7: return ProcessCapacity.count
        case 13: return 32 // shared kqueue pool
        case 11: return 8 // pseudoterminals
        case 4, 6, 9, 12, 14: return 0 // no cores, mlock, sockets, swap or shared umtx
        default: return nil
        }
    }

    private mutating func limit(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let key = r.x0 & 0xffff_ffff
        guard let ceiling = Self.ceiling(key) else { return .error(22) }
        let old = key == 7 ? processes : key == 8 ? descriptors : Limit(ceiling)
        if r.x8 == 194 {
            return UserSpace.write(r.x1, 16) { bytes in
                bytes.storeWord(old.current, at: 0)
                bytes.storeWord(old.maximum, at: 8)
            } ? .value(0) : .error(14)
        }
        guard let (soft, hard) = UserSpace.read(r.x1, 16, {
            ($0.littleWord(at: 0), $0.littleWord(at: 8))
        }) else { return .error(14) }
        // FreeBSD treats negative rlim_t requests as RLIM_INFINITY.
        let current = min(soft, UInt64(Int64.max))
        let maximum = min(hard, UInt64(Int64.max))
        guard uid == 0 || (current <= old.maximum && maximum <= old.maximum) else { return .error(1) }
        let floor: UInt64 = key == 7 ? 1 : 0
        var next = Limit(max(floor, min(maximum, ceiling)))
        next.current = max(floor, min(current, next.maximum))
        switch key {
        case 7: processes = next
        case 8: descriptors = next
        default:
            guard next.current == old.current, next.maximum == old.maximum else { return .error(45) }
        }
        return .value(0)
    }

    mutating func call(_ r: UserFrame, pid: UInt64, uid: UInt64) -> ResultCode? {
        switch r.x8 {
        case 487, 561: // cpuset_getaffinity, cpuset_getdomain for the calling task
            let domain = r.x8 == 561
            if domain && !(8...32).contains(r.x3) { return .error(34) }
            let level = r.x0 & 0xffff_ffff
            let which = r.x1 & 0xffff_ffff
            guard (1...3).contains(level) else { return .error(22) }
            guard which == 1 || which == 2 || which == 9 else { return .error(45) }
            guard r.x2 == .max || r.x2 == pid else { return .error(r.x2 > ProcessCapacity.count ? 3 : 45) }
            guard r.x3 != 0 else { return .error(34) }
            // CPU 0 is the only online processor. FreeBSD zero-extends the
            // kernel mask to the caller's cpusetsize, including old ABIs.
            guard UserSpace.write(r.x4, r.x3, { bytes in
                bytes.update(repeating: 0)
                bytes[0] = 1
            }) else { return .error(14) }
            if domain {
                // A single memory domain. FreeBSD defaults to first-touch.
                guard UserSpace.write(r.x5, 4, { bytes in
                    bytes.update(repeating: 0)
                    bytes[0] = 2
                }) else { return .error(14) }
            }
            return .value(0)
        case 96, 100: return priority(r, pid: pid, uid: uid)
        case 194, 195: return limit(r, uid: uid)
        case 523:
            guard r.x1 > classLength else { return .error(34) } // ERANGE
            return UserSpace.write(r.x0, UInt64(classLength + 1)) { bytes in
                for i in 0...classLength { bytes[i] = loginClass[i] }
            } ? .value(0) : .error(14)
        case 524: return uid == 0 ? setClass(r.x0) : .error(1)
        default: return nil
        }
    }
}
