// FreeBSD 15.2, arm64. See sys/sys/syscall.h and sys/arm64/arm64/vm_machdep.c.
// Use typed results so a failed call can never silently report success.
enum ResultCode {
    case value(UInt64)
    case error(UInt64)

    func apply(to frame: inout UserFrame) {
        #if arch(x86_64)
        switch self {
        case .value(let n):
            frame.x8 = n  // rax
            frame.x2 = 0  // rdx
            frame.pstate &= ~1
        case .error(let errno):
            frame.x8 = errno
            frame.pstate |= 1
        }
        #else
        let carry: UInt64 = 1 << 29
        switch self {
        case .value(let n):
            frame.x0 = n
            frame.x1 = 0
            frame.pstate &= ~carry
        case .error(let errno):
            frame.x0 = errno
            frame.pstate |= carry
        }
        #endif
    }
}

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var n: UInt64 = 0
        for i in 0..<8 { n |= UInt64(self[offset + i]) << (8 * i) }
        return n
    }
}

struct Process {
    private struct Zombie {
        let pid: UInt64
        let group: UInt64
        let status: UInt64
    }
    private var children = InlineArray<8, Zombie?>(repeating: nil)
    private var ppid: UInt64
    private var depth: UInt64
    private var info = ProcessInfo()
    private var fs = Filesystem()
    private var inheritZero: (UInt64, UInt64)?

    private func collect(_ vector: UInt64, environment: Bool,
                         into args: inout ExecArguments) -> UInt64? {
        if environment && vector == 0 { return nil }
        var slot = vector
        while true {
            guard let pointer = UserSpace.read(slot, 8, { $0.littleWord(at: 0) }) else { return 14 }
            if pointer == 0 { return !environment && slot == vector ? 22 : nil }
            guard let fits = UserSpace.string(pointer, { args.append($0, environment: environment) })
            else { return 14 }
            if !fits { return 7 } // E2BIG
            slot += 8  // bounded by UserSpace.read
        }
    }

    private mutating func exec(_ r: inout UserFrame) -> ResultCode? {
        var args = ExecArguments()
        if let e = collect(r.x1, environment: false, into: &args) { return .error(e) }
        if let e = collect(r.x2, environment: true, into: &args) { return .error(e) }
        // Resolve the path and stage argv/envp while the previous space is valid.
        var updated = info
        guard UserSpace.string(r.x0, { path in updated.rename(path); return true }) == true
        else { return .error(14) }
        let loaded = fs.withExecutable(r.x0) { bytes -> UserFrame? in
            guard let executable = Executable.load(bytes),
                  let sp = UserSpace.prepare(executable.image, args) else { return nil }
            return Self.entry(pc: executable.start, stack: sp)
        }
        guard let loaded else { return .error(2) }
        guard let registers = loaded else { return .error(8) }
        r = registers
        info = updated
        anon = AnonymousMemory()
        inheritZero = nil
        guardAllocated = false
        fs.onExec()
        signals.onExec()
        return nil
    }

    private mutating func fork(_ frame: UserFrame) -> ResultCode {
        guard depth < 2 else { return .error(35) }
        var slot = 0
        while slot < children.count && children[slot] != nil { slot += 1 }
        guard slot < children.count else { return .error(35) }
        var child = self
        child.info.pushParent(pid: pid, ppid: ppid, uid: uid, group: group, session: session, tty: fs.controllingTTY)
        child.ppid = pid
        // Give each active parent a disjoint PID range, including zombies.
        child.pid = 2 + depth + (uid == 0 ? 0 : 1) + UInt64(2 * slot)
        child.depth += 1
        child.children = .init(repeating: nil)
        var registers = frame
        ResultCode.value(0).apply(to: &registers)
        #if arch(x86_64)
        registers.x2 = 1
        #else
        registers.x1 = 1
        #endif
        guard UserSpace.clone(into: Int(depth + 1)) else { return .error(12) }
        UserSpace.activate(Int(depth + 1))
        if let (va, size) = inheritZero { UserSpace.clearOnFork(va, size) }
        child.fs.onFork()
        let status = child.resume(&registers, isChild: true)
        child.fs.onExit()
        UserSpace.activate(Int(depth))
        UserSpace.destroy(Int(depth + 1))
        children[slot] = Zombie(pid: child.pid, group: child.group, status: status)
        return .value(child.pid)
    }

    private mutating func wait(_ r: UserFrame) -> ResultCode {
        let requested = Int64(Int32(truncatingIfNeeded: r.x0))
        guard r.x2 & 0xffff_fff8 == 0 else { return .error(22) }
        for slot in 0..<children.count {
            guard let child = children[slot] else { continue }
            guard requested == -1 || requested == child.pid ||
                  (requested == 0 && child.group == group) ||
                  (requested < -1 && -requested == child.group) else { continue }
            if r.x1 != 0 && !UserSpace.write(r.x1, 4, { bytes in
                for i in 0..<4 { bytes[i] = UInt8(truncatingIfNeeded: child.status >> (i * 8)) }
            }) { return .error(14) }
            // No resource accounting yet. Return a zero-initialized LP64 rusage.
            if r.x3 != 0 && !UserSpace.write(r.x3, 144, { $0.update(repeating: 0) }) {
                return .error(14)
            }
            children[slot] = nil
            return .value(child.pid)
        }
        return .error(10) // ECHILD
    }

    private var pid: UInt64
    private var session: UInt64 = 0
    private var group: UInt64 = 0
    private var login = false
    private let uid: UInt64
    private var signals = SignalState()

    init(path: StaticString, asInit: Bool = false) {
        pid = asInit ? 1 : 2
        ppid = asInit ? 0 : 1
        depth = 0
        uid = asInit ? 0 : 1000
        if !asInit { session = 2; group = 2 }
        path.withUTF8Buffer { buffer in
            // The command is copied out of this borrowed literal.
            unsafe info.rename(buffer.span)
        }
    }
    private var anon = AnonymousMemory()
    private var guardAllocated = false

    private func output(_ address: UInt64, _ count: UInt64) -> ResultCode {
        if count == 0 { return .value(0) }
        return UserSpace.read(address, count) { bytes in
            for i in 0..<bytes.count { fs.writeConsole(bytes[i]) }
            return ResultCode.value(count)
        } ?? .error(14)
    }

    private func writev(_ address: UInt64, _ count: UInt64) -> ResultCode {
        guard count <= 1024 else { return .error(22) }
        if count == 0 { return .value(0) }
        return UserSpace.read(address, count * 16) { vectors -> ResultCode in
            var total: UInt64 = 0
            for i in 0..<Int(count) {
                let base = vectors.littleWord(at: i * 16)
                let length = vectors.littleWord(at: i * 16 + 8)
                switch output(base, length) {
                case .value(let n): total += n
                case .error(let e): return total == 0 ? .error(e) : .value(total)
                }
            }
            return .value(total)
        } ?? .error(14)
    }

    private mutating func mmap(_ r: UserFrame) -> ResultCode {
        // The FreeBSD ABI passes flags and the file descriptor as int.
        let flags = r.x3 & 0xffff_ffff
        let prot = r.x2 & 0xffff_ffff
        let fd = r.x4 & 0xffff_ffff
        if !guardAllocated, r.x0 == 0x07df_f000, r.x1 == 4096, prot == 0,
           flags == 0x1000, fd == 0xffff_ffff, r.x5 == 0 {
            guardAllocated = true
            return .value(r.x0)
        }
        let options = flags & ~0x60000  // NOCORE, PREFAULT_READ
        var memory = anon
        if options & 0x2000 != 0 { // MAP_GUARD
            guard prot == 0, options & 0x00ff_ffff == 0x2000,
                  let va = memory.allocate(hint: r.x0, length: r.x1, protection: 0,
                                         flags: (options & 0xff00_0000) | 0x1002,
                                         descriptor: fd, offset: r.x5) else { return .error(22) }
            guard UserSpace.populate(va, r.x1, 0) else { return .error(12) }
            anon = memory
            return .value(va)
        }
        if options == 0x1012 { // fixed anonymous BSS on top of MAP_GUARD
            guard fd == 0xffff_ffff, r.x5 == 0,
                  UserSpace.installMapping(r.x0, r.x1, prot, nil, replacing: true)
            else { return .error(22) }
            return .value(r.x0)
        }
        if options == 2 || options == 0x12 { // MAP_PRIVATE, optionally MAP_FIXED
            let fixed = options == 0x12
            let result = fs.withContents(fd) { bytes -> ResultCode in
                guard r.x5 < UInt64(bytes.count), r.x5 & 4095 == 0 else { return .error(22) }
                let address: UInt64
                if fixed {
                    address = r.x0
                } else {
                    guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: 0,
                                                   flags: 0x1002, descriptor: .max, offset: 0)
                    else { return .error(12) }
                    address = va
                }
                let source = bytes.extracting(Int(r.x5)..<bytes.count)
                guard UserSpace.installMapping(address, r.x1, prot, source, replacing: fixed)
                else { return .error(22) }
                return .value(address)
            } ?? .error(9)
            if case .value = result { anon = memory }
            return result
        }
        guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: prot,
                                     flags: options, descriptor: fd, offset: r.x5)
        else { return .error(22) }
        guard UserSpace.populate(va, r.x1, prot) else { return .error(12) }
        anon = memory
        return .value(va)
    }

    mutating func dispatch(_ r: UserFrame) -> ResultCode {
        if let result = signals.call(r) { return result }
        if let result = fs.call(r, uid: uid) { return result }
        if let result = info.call(r, pid: pid, ppid: ppid, uid: uid, group: group, session: session, tty: fs.controllingTTY) {
            return result
        }
        if let result = SystemInfo.call(r) { return result }
        switch r.x8 {
        case 7: return wait(r)
        case 4, 121:  // write, writev
            return r.x8 == 4 ? output(r.x1, r.x2) : writev(r.x1, r.x2)
        case 36: return .value(0) // sync on volatile filesystems
        case 55:
            guard uid == 0 else { return .error(1) }
            guard r.x0 & 0x4008 != 0 else { return .error(45) }
            Console.write("System halted\n")
            power_off()
        case 20: return .value(pid)
        case 81: return .value(group)
        case 39: return .value(ppid)
        case 24, 25, 43, 47: return .value(uid)
        case 147:
            if group == pid { return .error(1) }
            group = pid
            session = pid
            fs.newSession(pid)
            return .value(pid)
        case 82: // setpgid
            let target = r.x0 == 0 ? pid : r.x0
            let desired = r.x1 == 0 ? target : r.x1
            if target != pid {
                // This scheduler runs the child to completion before resuming its parent.
                return .error(3)
            }
            guard pid != session, desired == pid || desired == group else { return .error(1) }
            group = desired
            return .value(0)
        case 207, 310:
            guard r.x0 == 0 || r.x0 == pid else { return .error(3) }
            return .value(r.x8 == 207 ? group : session)
        case 50:
            guard uid == 0 else { return .error(1) }
            guard UserSpace.string(r.x0, { $0.equals("root") }) == true else { return .error(22) }
            login = true
            return .value(0)
        case 49 where login:
            guard r.x1 >= 5 else { return .error(34) }
            return UserSpace.write(r.x0, 5) {
                $0[0] = 114; $0[1] = 111; $0[2] = 111; $0[3] = 116; $0[4] = 0
            } ? .value(0) : .error(14)
        case 390 where r.x0 == 0: return .error(2) // empty kernel environment
        case 22: return .error(22) // no unmountable filesystems
        case 79, 595: // getgroups
            guard Int32(truncatingIfNeeded: r.x0) >= 0 else { return .error(22) }
            if r.x0 == 0 { return .value(1) }
            let ok = UserSpace.write(r.x1, 4) { bytes in
                for i in 0..<4 { bytes[i] = UInt8(truncatingIfNeeded: uid >> (i * 8)) }
            }
            return ok ? .value(1) : .error(14)
        case 194: // getrlimit
            let limit: UInt64
            switch r.x0 {
            case 0: limit = UInt64(Int64.max)
            case 3: limit = 2 << 20
            case 4: limit = 0
            case 7: limit = UserSpace.pidMax
            case 8: limit = 19
            case 10: limit = 128 << 20
            default: return .error(22)
            }
            return UserSpace.write(r.x1, 16) {
                $0.storeWord(limit, at: 0)
                $0.storeWord(limit, at: 8)
            } ? .value(0) : .error(14)
        case 253: return .value(0)     // issetugid
        case 54: return .error(25)     // ENOTTY
        case 73, 74:
            return UserSpace.change(r.x0, r.x1, r.x8 == 73 ? nil : r.x2) ? .value(0) : .error(22)
        case 432:  // thr_self
            return UserSpace.write(r.x0, 8) { bytes in
                bytes.update(repeating: 0)
                bytes[0] = UInt8(pid)
            } ? .value(0) : .error(14)
        case 477: return mmap(r)
        case 250: // minherit(INHERIT_ZERO) for libc arc4random state
            guard r.x2 == 3, r.x0 >= AnonymousMemory.lowerBound,
                  r.x0 < AnonymousMemory.upperBound, r.x0 & 4095 == 0,
                  r.x1 > 0, r.x1 <= AnonymousMemory.upperBound - r.x0,
                  UserSpace.accessible(r.x0, r.x1) else { return .error(22) }
            guard inheritZero == nil else { return .error(12) }
            inheritZero = (r.x0, r.x1)
            return .value(0)
        case 563: // getrandom
            guard r.x2 == 0 else { return .error(22) }
            var failed = false
            let ok = UserSpace.write(r.x0, r.x1) { bytes in
                var bits: UInt64 = 0
                for i in 0..<bytes.count {
                    if i % 8 == 0 {
                        bits = cpu_random()
                        if bits == 0 { failed = true; return }
                    }
                    bytes[i] = UInt8(truncatingIfNeeded: bits)
                    bits >>= 8
                }
            }
            if failed { return .error(5) }
            return ok ? .value(r.x1) : .error(14)
        default: return .error(78)  // ENOSYS, including unavailable Capsicum
        }
    }

    mutating func run(pc: UInt64, stack: UInt64) -> UInt64 {
        var r = Self.entry(pc: pc, stack: stack)
        let status = resume(&r, isChild: false)
        fs.onExit()
        return status >> 8
    }

    static func entry(pc: UInt64, stack: UInt64) -> UserFrame {
        var r = UserFrame()
        r.pc = pc
        #if arch(x86_64)
        r.sp = stack - 8
        r.pstate = 2
        #else
        r.sp = stack
        #endif
        r.x0 = stack
        return r
    }

    private mutating func resume(_ r: inout UserFrame, isChild: Bool) -> UInt64 {
        while true {
            // Assembly saves and restores the complete frame synchronously.
            let esr = unsafe run_user(&r)
            #if arch(x86_64)
            let syscall = esr == 0
            #else
            let syscall = esr >> 26 == 0x15 && esr & 0xffff == 0
            #endif
            guard syscall else {
                if isChild {
                    #if arch(x86_64)
                    switch esr & 255 {
                    case 0, 16, 19: return 8  // SIGFPE
                    case 6: return 4          // SIGILL
                    case 1, 3: return 5       // SIGTRAP
                    default: return 11        // SIGSEGV
                    }
                    #else
                    switch esr >> 26 {
                    case 0: return 4
                    case 0x3c: return 5
                    case 0x22, 0x26: return 10 // SIGBUS
                    default: return 11
                    }
                    #endif
                }
                Console.write("FAIL user fault ")
                Console.fault(esr, r.pc, r.far)
            }
            // libc and libthr also use syscall(2) and __syscall(2).
            if r.x8 == 0 || r.x8 == 198 {
                r.x8 = r.x0
                r.x0 = r.x1
                r.x1 = r.x2
                r.x2 = r.x3
                r.x3 = r.x4
                r.x4 = r.x5
                #if arch(arm64)
                r.x5 = r.x6
                #else
                r.x5 = UserSpace.read(r.sp &+ 8, 8) { $0.littleWord(at: 0) } ?? 0
                #endif
            }
            #if TRACE
            Console.write("svc "); Console.hex(r.x8)
            Console.write(" "); Console.hex(r.x0)
            Console.write(" "); Console.hex(r.x1)
            Console.write(" "); Console.hex(r.x2)
            Console.write(" "); Console.hex(r.x3)
            Console.write(" "); Console.hex(r.x4)
            Console.write(" "); Console.hex(r.x5)
            Console.write("\n")
            #endif
            if r.x8 == 1 { return (r.x0 & 255) << 8 }
            if r.x8 == 2 || r.x8 == 66 {
                let result = fork(r)
                result.apply(to: &r)
                continue
            }
            if r.x8 == 59 {
                if let failure = exec(&r) { failure.apply(to: &r) }
                continue
            }
            #if arch(x86_64)
            if r.x8 == 165 {
                let result = Self.sysarch(&r)
                result.apply(to: &r)
                continue
            }
            #endif
            let result = dispatch(r)
            result.apply(to: &r)
        }
    }
}

#if arch(x86_64)
extension Process {
    fileprivate static func sysarch(_ r: inout UserFrame) -> ResultCode {
        switch r.x0 {
        case 129, 136: // AMD64_SET_FSBASE, AMD64_SET_TLSBASE
            guard let base = UserSpace.read(r.x1, 8, { $0.littleWord(at: 0) }) else {
                return .error(14)
            }
            guard base < 0x0800_0000 else { return .error(22) }
            r.tls = base
            return .value(0)
        case 128, 135:
            let base = r.tls
            let ok = UserSpace.write(r.x1, 8) { bytes in
                for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: base >> (i * 8)) }
            }
            return ok ? .value(0) : .error(14)
        default: return .error(22)
        }
    }
}
#endif
