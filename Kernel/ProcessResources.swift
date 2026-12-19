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
    private var fileSize = Limit(UInt64(Int64.max))
    var fileSizeLimit: UInt64 { fileSize.current }
    // The main stack grows down from 128 MiB. The trampoline at
    // 112 MiB and all anonymous mappings stay outside this reservation.
    static let initialStack: UInt64 = 2 << 20
    static let maximumStack: UInt64 = 8 << 20
    private var stack = Limit(ProcessResources.maximumStack)
    var stackLimit: UInt64 { stack.current }
    private var locked = Limit(ProcessResources.ceiling(6)!)
    var lockLimit: UInt64 { locked.current }
    #if arch(x86_64)
    // Both limits are currently immutable (see limit below).
    var dataLimit: UInt64 { Self.ceiling(2)! }
    var virtualLimit: UInt64 { Self.ceiling(10)! }
    #endif
    private var descriptors = Limit(UInt64(DescriptorCapacity.perProcess))
    var timerOnline = false

    // sys/kern/subr_prof.c. Each delivered user timer interrupt contributes
    // one sample. Fork copies this state. Successful exec discards it.
    private struct Profile {
        let address, size, offset, scale: UInt64
    }
    private var profile: Profile?

    private mutating func configureProfile(_ r: UserFrame) -> ResultCode {
        let scale = r.x3 & 0xffff_ffff
        guard scale <= 65536 else { return .error(22) }
        guard scale == 0 || timerOnline else { return .error(45) }
        profile = scale == 0 ? nil : Profile(address: r.x0, size: r.x1, offset: r.x2, scale: scale)
        return .value(0)
    }

    mutating func stopProfiling() { profile = nil }

    mutating func sample(_ pc: UInt64) {
        guard let p = profile, pc >= p.offset else { return }
        let (scaled, overflow) = (pc - p.offset).multipliedReportingOverflow(by: p.scale)
        let i = (scaled >> 16) & ~UInt64(1)
        guard !overflow, i < p.size, p.size - i >= 2 else { return }
        let (address, wraps) = p.address.addingReportingOverflow(i)
        guard !wraps, UserSpace.write(address, 2, { data in
            let count = (UInt16(data[0]) | UInt16(data[1]) << 8) &+ 1
            data[0] = UInt8(truncatingIfNeeded: count)
            data[1] = UInt8(count >> 8)
        }) else { stopProfiling(); return }
    }

    // Keep the FreeBSD rtprio representation in each saved thread. A
    // smaller native priority is more urgent, the reverse of sched_param.
    struct Priority {
        enum Kind: UInt8 {
            case roundRobin = 2, normal = 3, fifo = 10
            var policy: UInt32 {
                switch self {
                case .fifo: 1 // SCHED_FIFO
                case .normal: 2 // SCHED_OTHER
                case .roundRobin: 3 // SCHED_RR
                }
            }
        }
        var kind: Kind = .normal
        var value: UInt8 = 83
        var realtime: Bool { kind != .normal }
        var posix: UInt8 { (realtime ? 31 : 167) - value }
        var rank: UInt8 { (realtime ? 8 : 56) + value }

        func query(_ r: UserFrame) -> ResultCode {
            if r.x8 == 330 { return .value(UInt64(kind.policy)) } // sched_getscheduler
            return UserSpace.write(r.x1, 4) { bytes in // sched_getparam
                bytes.update(repeating: 0)
                bytes[0] = posix
            } ? .value(0) : .error(14)
        }
    }
    var scheduling = Priority()
    private(set) var nice: Int32 = 0
    private(set) var loginClass = InlineArray<33, UInt8>(repeating: 0) // MAXLOGNAME
    private var classLength = 0

    init() {
        stack.current = Self.initialStack
        let name = "default".utf8Span.span
        for i in 0..<name.count { loginClass[i] = name[i] }
        classLength = name.count
    }

    var processLimit: UInt64 { processes.current }
    var descriptorLimit: Int { Int(descriptors.current) }
    // Scale the syscall budget by 0.5...1.5, independently of nice. The
    // midpoint preserves the default budget and timer preemption still wins.
    var sliceBudget: Int { (32 - Int(nice)) * (84 + Int(scheduling.posix)) / 168 }

    // FreeBSD 15.2 sys/priority.h and kern/ksched.c. SCHED_OTHER spans
    // PRI_MIN_TIMESHARE...PRI_MAX_TIMESHARE (56...223) in reverse order.
    private static func maximumPriority(_ policy: UInt32) -> UInt8? {
        switch policy {
        case 2: return 167
        case 1, 3: return 31
        default: return nil
        }
    }

    private mutating func schedule(_ r: UserFrame, pid: UInt64, uid: UInt64) -> ResultCode {
        let who = r.x0 & 0xffff_ffff
        let setting = r.x8 == 327 || r.x8 == 329
        var requested: UInt32 = 0
        if setting {
            // FreeBSD copies in struct sched_param (one signed int) before
            // looking up the PID or checking the privilege to change policy.
            guard let value = UserSpace.read(r.x8 == 327 ? r.x1 : r.x2, 4, { bytes in
                UInt32(bytes[0]) | UInt32(bytes[1]) << 8 |
                UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            }) else { return .error(14) }
            requested = value
        }
        guard who == 0 || who == pid else { return .error(who > ProcessCapacity.count ? 3 : 45) }
        switch r.x8 {
        case 327, 329: // sched_setparam, sched_setscheduler
            if r.x8 == 329 && uid != 0 { return .error(1) }
            let policy = r.x8 == 327 ? scheduling.kind.policy : UInt32(truncatingIfNeeded: r.x1)
            guard let maximum = Self.maximumPriority(policy), requested <= maximum else { return .error(22) }
            guard policy == 2 || timerOnline else { return .error(45) }
            let kind: Priority.Kind = policy == 2 ? .normal : (policy == 1 ? .fifo : .roundRobin)
            scheduling = Priority(kind: kind, value: maximum - UInt8(requested))
            return .value(0)
        case 328, 330: return scheduling.query(r)
        default: // sched_rr_get_interval returns the system quantum for any policy.
            guard timerOnline else { return .error(45) }
            return UserSpace.write(r.x1, 16) { bytes in
                bytes.storeWord(0, at: 0)
                bytes.storeWord(10_000_000, at: 8) // 100 Hz in both Arch timers
            } ? .value(0) : .error(14)
        }
    }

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
        // Filesystem capacity is independent of the process write limit.
        case 0, 1: return UInt64(Int64.max)
        #if XFCE
        #if PACKAGES
        case 5, 6: return UInt64(FrameAllocator.capacity) << 12
        case 10:
            return AnonymousMemory.upperBound + (AnonymousMemory.extendedEnd - AnonymousMemory.sparseStart)
        #else
        case 5, 6, 10: return 256 << 20
        #endif
        case 15: return 384 * 16384
        #elseif NATIVE_DISK
        case 5, 6: return UInt64(FrameAllocator.capacity) << 12
        case 10: return AnonymousMemory.upperBound
        case 15: return 384 * 16384
        #else
        case 5, 6, 10: return 128 << 20    // resident and virtual address space
        case 15: return 8 * 16384       // pipe queues
        #endif
        case 2: return 32 << 20
        case 3: return maximumStack
        case 7: return ProcessCapacity.count
        case 8: return UInt64(DescriptorCapacity.perProcess)
        case 13: return 32 // shared kqueue pool
        case 11: return 8 // pseudoterminals
        case 4, 9, 12, 14: return 0 // no cores, sockets, swap or shared umtx
        default: return nil
        }
    }

    private mutating func limit(_ r: UserFrame, uid: UInt64,
                                resizeStack: (UInt64, UInt64) -> Bool) -> ResultCode {
        let key = r.x0 & 0xffff_ffff
        guard let ceiling = Self.ceiling(key) else { return .error(22) }
        let old: Limit
        switch key {
        case 1: old = fileSize
        case 3: old = stack
        case 6: old = locked
        case 7: old = processes
        case 8: old = descriptors
        default: old = Limit(ceiling)
        }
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
        case 1: fileSize = next
        case 3:
            guard old.current == next.current || resizeStack(old.current, next.current) else { return .error(12) }
            stack = next
        case 6: locked = next
        case 7: processes = next
        case 8: descriptors = next
        default:
            guard next.current == old.current, next.maximum == old.maximum else { return .error(45) }
        }
        return .value(0)
    }

    mutating func call(_ r: UserFrame, pid: UInt64, uid: UInt64,
                       resizeStack: (UInt64, UInt64) -> Bool = { _, _ in false }) -> ResultCode? {
        switch r.x8 {
        case 44: return configureProfile(r)
        case 89: return .value(descriptors.current) // getdtablesize
        case 327...330, 334: return schedule(r, pid: pid, uid: uid)
        case 332, 333: // sched_get_priority_max, sched_get_priority_min
            guard let maximum = Self.maximumPriority(UInt32(truncatingIfNeeded: r.x0))
            else { return .error(22) }
            return .value(r.x8 == 332 ? UInt64(maximum) : 0)
        case 581: return .value(0) // sched_getcpu, CPU 0 is the only online processor
        case 96, 100: return priority(r, pid: pid, uid: uid)
        case 194, 195: return limit(r, uid: uid, resizeStack: resizeStack)
        case 523:
            guard r.x1 > classLength else { return .error(34) } // ERANGE
            return UserSpace.write(r.x0, UInt64(classLength + 1)) { bytes in
                for i in 0...classLength { bytes[i] = loginClass[i] }
            } ? .value(0) : .error(14)
        case 524: return uid == 0 ? setClass(r.x0) : .error(1)
        default: return nil
        }
    }

    static func copyAffinity(_ r: UserFrame, policy: UInt32) -> ResultCode {
        if r.x8 == 561 && !(8...32).contains(r.x3) { return .error(34) }
        guard r.x3 != 0 else { return .error(34) }
        guard UserSpace.write(r.x4, r.x3, { bytes in
            bytes.update(repeating: 0)
            bytes[0] = 1
        }) else { return .error(14) }
        if r.x8 == 561 {
            guard UserSpace.write(r.x5, 4, { bytes in
                bytes.update(repeating: 0)
                bytes[0] = UInt8(truncatingIfNeeded: policy)
            }) else { return .error(14) }
        }
        return .value(0)
    }
}
