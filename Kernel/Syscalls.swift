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
    private var pid: UInt64 = 2
    private var anon = AnonymousMemory()
    private var guardAllocated = false

    private func output(_ address: UInt64, _ count: UInt64) -> ResultCode {
        if count == 0 { return .value(0) }
        return UserSpace.read(address, count) { bytes in
            for i in 0..<bytes.count { uart_write(bytes[i]) }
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

    mutating func dispatch(_ r: UserFrame) -> ResultCode {
        switch r.x8 {
        case 3 where r.x0 == 0:
            if r.x2 == 0 { return .value(0) }
            var count = 0
            let ok = UserSpace.write(r.x1, min(r.x2, 1024)) { bytes in
                while count < bytes.count {
                    let input = uart_read()
                    if input == 4 { break }
                    if input == 8 || input == 127 {
                        if count > 0 {
                            count -= 1
                            Console.write("\u{8} \u{8}")
                        }
                        continue
                    }
                    let byte: UInt8 = input == 13 ? 10 : input
                    bytes[count] = byte
                    count += 1
                    uart_write(byte)
                    if byte == 10 { break }
                }
            }
            return ok ? .value(UInt64(count)) : .error(14)
        case 4, 121:  // write, writev
            guard r.x0 == 1 || r.x0 == 2 else { return .error(9) }
            return r.x8 == 4 ? output(r.x1, r.x2) : writev(r.x1, r.x2)
        case 20: return .value(pid)
        case 81: return .value(2) // getpgrp
        case 39: return .value(pid == 2 ? 1 : 2)      // getppid
        case 24, 25, 43, 47: return .value(1000)
        case 253: return .value(0)     // issetugid
        case 5, 33, 58, 499, 500, 552: return .error(2) // no filesystem yet
        case 54: return .error(25)     // ENOTTY
        case 73, 74:
            return UserSpace.change(r.x0, r.x1, r.x8 == 73 ? nil : r.x2) ? .value(0) : .error(22)
        case 432:  // thr_self
            return UserSpace.write(r.x0, 8) { bytes in
                bytes.update(repeating: 0)
                bytes[0] = UInt8(pid)
            } ? .value(0) : .error(14)
        case 477:
            // libthr reserves this inaccessible page below the initial stack.
            if !guardAllocated, r.x0 == 0x07df_f000, r.x1 == 4096, r.x2 == 0,
               r.x3 == 0x1000, UInt32(truncatingIfNeeded: r.x4) == .max, r.x5 == 0 {
                guardAllocated = true
                return .value(r.x0)
            }
            guard let va = anon.allocate(hint: r.x0, length: r.x1, protection: r.x2,
                                         flags: r.x3, descriptor: r.x4, offset: r.x5)
            else { return .error(22) }
            UserSpace.populate(va, r.x1, r.x2)
            return .value(va)
        case 250: // minherit(INHERIT_ZERO). This kernel cannot fork.
            guard r.x2 == 3, r.x0 >= AnonymousMemory.lowerBound,
                  r.x0 < AnonymousMemory.upperBound, r.x0 & 4095 == 0,
                  UserSpace.accessible(r.x0, r.x1) else { return .error(22) }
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
        case 326:  // __getcwd
            guard r.x1 >= 2 else { return .error(34) }
            return UserSpace.write(r.x0, 2) { $0[0] = 47; $0[1] = 0 } ? .value(0) : .error(14)
        default: return .error(78)  // ENOSYS, including unavailable Capsicum
        }
    }

    mutating func run(pc: UInt64, stack: UInt64) -> UInt64 {
        var r = Self.entry(pc: pc, stack: stack)
        return resume(&r)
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

    private mutating func resume(_ r: inout UserFrame) -> UInt64 {
        while true {
            // Assembly saves and restores the complete frame synchronously.
            let esr = unsafe run_user(&r)
            #if arch(x86_64)
            let syscall = esr == 0
            #else
            let syscall = esr >> 26 == 0x15 && esr & 0xffff == 0
            #endif
            guard syscall else {
                Console.write("FAIL user fault ")
                Console.fault(esr, r.pc, r.far)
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
            if r.x8 == 1 { return r.x0 & 255 }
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
