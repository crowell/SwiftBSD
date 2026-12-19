// FreeBSD 15.2 LP64 ptrace records for an opted-in child. The scheduler
// owns the stopped register frame. An entry can resume exactly once, and
// a sleeping syscall keeps the same argument snapshot until completion.
struct ChildTrace {
    #if arch(x86_64)
    static let stepMask: UInt64 = 1 << 8 // RFLAGS.TF
    #else
    static let stepMask: UInt64 = 1 << 21 // SPSR.SS
    #endif

    var owner: UInt64 = 0
    var flags: UInt64 = 0
    var childPID: UInt64 = 0
    var signal: UInt64 = 0
    // An external PT_ATTACH stop is reported by wait4 but has no TDB_XSIG.
    // Its PT_LWPINFO event is PL_EVENT_NONE, unlike a delivered signal stop.
    var hasSignalEvent = true
    var resumeSignal = false
    var resumeEntry = false
    // PT_SUSPEND is a debugger hold on this thread, independent of the
    // process-wide trace stop. PT_RESUME clears it before PT_CONTINUE.
    var suspended = false
    var executing = false
    var restoredFrame = false
    #if arch(x86_64)
    // FreeBSD's per-LWP PCB debug register image.  An unarmed image is
    // faithful to the hardware: SwiftBSD does not enable DR7 watchpoints.
    private var dbregs = InlineArray<8, UInt64>(repeating: 0)

    func getDBRegs(_ address: UInt64) -> ResultCode {
        UserSpace.write(address, 128) { out in
            out.update(repeating: 0)
            for i in 0..<4 { out.put(i * 8, dbregs[i]) }
            out.put(48, dbregs[6])
            out.put(56, dbregs[7])
        } ? .value(0) : .error(14)
    }

    mutating func setDBRegs(_ address: UInt64) -> ResultCode {
        var next = dbregs
        guard UserSpace.read(address, 128, { input in
            for i in 0..<4 { next[i] = input.littleWord(at: i * 8) }
            next[6] = input.littleWord(at: 48)
            next[7] = input.littleWord(at: 56)
            return true
        }) == true else { return .error(14) }
        guard next[6] >> 32 == 0, next[7] >> 32 == 0 else { return .error(22) }
        for i in 0..<4 {
            if (next[7] >> (16 + i * 4)) & 3 == 2 { return .error(22) }
        }
        // Enabling a hardware breakpoint needs DR state in every CPU's
        // switch path and a #DB trap.  Do not accept an armed image until
        // those execution semantics exist; software INT3 remains usable.
        guard next[7] & 0xff == 0 else { return .error(45) }
        dbregs = next
        return .value(0)
    }

    mutating func clearDBRegsOnExec() {
        dbregs = InlineArray<8, UInt64>(repeating: 0)
    }
    #endif
    private var number: UInt64 = 0
    private var count = 0
    private var args = InlineArray<8, UInt64>(repeating: 0)

    // Native syscall slot counts from FreeBSD 15.2-RELEASE 188a89823921,
    // sys/kern/init_sysent.c sy_narg and sys/sys/sysproto.h argument
    // records. A zero marks an empty argument list or an absent handler.
    private static let counts: InlineArray<606, UInt8> = [
        // 0...31
        0, 1, 0, 3, 3, 3, 1, 4, 0, 2, 1, 0, 1, 1, 3, 2, 3, 1, 3, 0, 0, 4, 2, 1, 0, 0, 4, 3, 3, 6, 3, 3,
        // 32...63
        3, 2, 2, 2, 0, 2, 0, 0, 0, 1, 0, 0, 4, 4, 0, 0, 0, 2, 1, 1, 0, 2, 3, 1, 1, 2, 3, 3, 1, 1, 0, 0,
        // 64...95
        0, 3, 0, 0, 0, 0, 0, 0, 1, 2, 3, 3, 0, 0, 3, 2, 2, 0, 2, 3, 0, 1, 2, 0, 0, 0, 2, 0, 3, 5, 0, 1,
        // 96...127
        3, 3, 3, 0, 2, 0, 0, 0, 3, 5, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 2, 5, 0, 3, 3, 2, 3, 2, 0, 2, 2,
        // 128...159
        2, 0, 0, 2, 2, 6, 2, 4, 2, 1, 2, 0, 2, 0, 0, 0, 0, 0, 0, 0, 4, 0, 0, 0, 0, 0, 4, 2, 0, 2, 2, 0,
        // 160...191
        2, 2, 2, 2, 1, 2, 3, 0, 0, 5, 6, 4, 0, 5, 5, 1, 1, 0, 0, 0, 0, 1, 1, 1, 0, 0, 0, 0, 2, 2, 2, 2,
        // 192...223
        2, 0, 2, 2, 4, 7, 0, 4, 3, 3, 6, 2, 2, 1, 2, 1, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 3, 0,
        // 224...255
        0, 2, 4, 5, 3, 0, 1, 3, 2, 2, 2, 3, 1, 4, 2, 1, 2, 1, 1, 1, 4, 0, 0, 3, 1, 0, 3, 1, 0, 0, 3, 1,
        // 256...287
        1, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0, 2, 0, 2, 0, 2, 2, 2, 0, 0, 0, 0, 0, 0, 0,
        // 288...319
        0, 4, 4, 0, 0, 0, 0, 0, 0, 2, 2, 2, 1, 2, 1, 1, 1, 1, 1, 1, 2, 1, 1, 3, 3, 0, 1, 3, 2, 1, 1, 1,
        // 320...351
        4, 0, 0, 0, 1, 0, 2, 2, 2, 3, 1, 0, 1, 1, 2, 2, 7, 3, 1, 5, 3, 1, 3, 1, 1, 3, 2, 3, 3, 3, 3, 2,
        // 352...383
        2, 3, 3, 5, 5, 5, 3, 2, 3, 3, 0, 6, 0, 0, 0, 0, 0, 0, 0, 5, 5, 3, 1, 0, 2, 7, 3, 0, 0, 0, 0, 0,
        // 384...415
        1, 1, 2, 2, 2, 2, 4, 2, 2, 7, 3, 3, 2, 2, 2, 0, 1, 1, 1, 1, 2, 5, 1, 2, 1, 2, 2, 2, 5, 5, 3, 4,
        // 416...447
        3, 1, 0, 0, 0, 1, 1, 2, 1, 3, 3, 2, 3, 2, 3, 1, 1, 2, 1, 1, 1, 4, 4, 4, 0, 2, 1, 1, 2, 2, 3, 1,
        // 448...479
        1, 1, 1, 2, 2, 1, 5, 2, 3, 4, 3, 5, 5, 2, 1, 3, 2, 2, 3, 0, 0, 0, 0, 2, 7, 7, 7, 4, 4, 6, 3, 2,
        // 480...511
        2, 3, 3, 1, 1, 3, 4, 5, 5, 4, 4, 5, 3, 4, 3, 5, 3, 3, 4, 4, 4, 4, 3, 3, 1, 0, 3, 3, 1, 1, 4, 3,
        // 512...543
        3, 2, 0, 3, 0, 1, 2, 2, 2, 0, 6, 2, 1, 4, 4, 4, 4, 4, 3, 4, 6, 2, 3, 3, 2, 2, 4, 4, 4, 4, 2, 1,
        // 544...575
        4, 4, 2, 4, 0, 0, 1, 2, 4, 2, 4, 2, 2, 3, 2, 4, 6, 6, 6, 3, 4, 2, 3, 3, 4, 6, 6, 5, 3, 2, 5, 3,
        // 576...605
        1, 3, 1, 1, 5, 0, 2, 1, 3, 2, 2, 4, 5, 3, 1, 3, 3, 4, 2, 2, 2, 1, 1, 0, 3, 5, 5, 2, 3, 5,
    ]

    private static func argumentCount(_ number: UInt64) -> Int {
        guard number < counts.count else { return 0 }
        #if arch(arm64)
        // std.arm64 starts compatibility at FreeBSD 11.
        switch number {
        case 18, 157, 158, 162, 163, 164, 173, 174, 197, 199, 200, 201, 297,
             318, 319, 320, 336, 342, 344, 434, 435: return 0
        default: break
        }
        #endif
        return Int(counts[Int(number)])
    }

    mutating func begin(_ frame: UserFrame) {
        number = frame.x8
        count = Self.argumentCount(number)
        args = [frame.x0, frame.x1, frame.x2, frame.x3, frame.x4, frame.x5, 0, 0]
        if count > 6 {
            #if arch(x86_64)
            #if NETWORK
            if (472...474).contains(number) { args[6] = frame.x15 }
            else { args[6] = UserSpace.read(frame.sp &+ 8, 8) { $0.littleWord(at: 0) } ?? 0 }
            #else
            args[6] = UserSpace.read(frame.sp &+ 8, 8) { $0.littleWord(at: 0) } ?? 0
            #endif
            #else
            args[6] = frame.x6
            #endif
        }
        childPID = 0
        signal = 0
        flags = 0
        restoredFrame = false
        executing = true
    }

    func arguments(_ address: UInt64, size: UInt64) -> ResultCode {
        guard flags & 12 != 0 else { return .error(22) }
        return UserSpace.write(address, min(size, 64)) { out in
            for i in 0..<out.count {
                let value = i / 8 < count ? args[i / 8] : 0
                out[i] = UInt8(truncatingIfNeeded: value >> ((i % 8) * 8))
            }
        } ? .value(0) : .error(14)
    }

    func result(_ address: UInt64, size: UInt64, frame: UserFrame) -> ResultCode {
        guard flags & 8 != 0 else { return .error(22) }
        var values = InlineArray<3, UInt64>(repeating: 0)
        if flags & 16 != 0 || restoredFrame {
            // Successful exec and context restores install a frame without a
            // normal result. FreeBSD exposes EJUSTRETURN in sr_error.
            values[2] = 0xffff_fffe
        } else {
            #if arch(x86_64)
            if frame.pstate & 1 == 0 { values[0] = frame.x8; values[1] = frame.x2 }
            else { values[2] = frame.x8 }
            #else
            if frame.pstate & (1 << 29) == 0 { values[0] = frame.x0; values[1] = frame.x1 }
            else { values[2] = frame.x0 }
            #endif
        }
        return UserSpace.write(address, min(size, 24)) { out in
            for i in 0..<out.count {
                out[i] = UInt8(truncatingIfNeeded: values[i / 8] >> ((i % 8) * 8))
            }
        } ? .value(0) : .error(14)
    }

    func lwpInfo(_ address: UInt64, size: UInt64, tid: UInt64, name: ProcessInfo.Command,
                 signals: borrowing SignalState) -> ResultCode {
        guard size > 0, size <= 160 else { return .error(22) }
        var buffer = InlineArray<160, UInt8>(repeating: 0)
        do {
            var out = buffer.mutableSpan
            out.put(0, tid, width: 4)
            out.put(4, hasSignalEvent ? 1 : 0, width: 4)
            out.put(8, flags, width: 4)
            out.put(12, signals.block.lo)
            out.put(20, signals.block.hi)
            out.put(28, signals.pending.mask.lo)
            out.put(36, signals.pending.mask.hi)
            if let info = signals.traceNotice, signal != 0 {
                if size >= 128 {
                    out.put(8, flags | 32, width: 4)
                    out.put(48, signal)
                    out.put(56, info.origin)
                    out.put(64, info.uidAndStatus)
                    out.put(80, info.payload)
                    out.put(88, info.reason)
                }
            }
            for i in 0..<name.count { out[128 + i] = name[i] }
            if flags & 0x40 != 0 { out.put(148, childPID, width: 4) }
            if flags & 12 != 0 {
                out.put(152, number, width: 4)
                out.put(156, UInt64(count), width: 4)
            }
        }
        return UserSpace.write(address, size) { out in
            for i in 0..<out.count { out[i] = buffer[i] }
        } ? .value(0) : .error(14)
    }

    // PT_IO requests from the authorized tracer. The child is stopped and
    // all workers have joined. Never retain an alias or user span across an
    // address-space switch; always restore the tracer's active tables.
    static func transferData(_ address: UInt64, child: Int, parent: Int) -> ResultCode {
        guard let io = UserSpace.read(address, 32, { input in
            (input.littleWord(at: 0) & 0xffff_ffff, input.littleWord(at: 8),
             input.littleWord(at: 16), input.littleWord(at: 24))
        }) else { return .error(14) }
        guard (1...4).contains(io.0) else { return .error(22) }
        let writing = io.0 == 2 || io.0 == 4
        let source = io.1, destination = io.2, size = io.3
        guard source <= UInt64.max - size, destination <= UInt64.max - size else { return .error(14) }
        var buffer = InlineArray<4096, UInt8>(repeating: 0)
        var offset: UInt64 = 0
        while offset < size {
            let n = min(min(size - offset, 4096 - ((source + offset) & 4095)),
                        4096 - ((destination + offset) & 4095))
            if writing {
                guard UserSpace.read(destination + offset, n, { data in
                    for i in 0..<data.count { buffer[i] = data[i] }
                    return true
                }) == true else { return .error(14) }
                UserSpace.activate(child)
                let wrote = UserSpace.debugWrite(source + offset, n) { out in
                    for i in 0..<out.count { out[i] = buffer[i] }
                }
                UserSpace.activate(parent)
                guard wrote else { return .error(14) }
            } else {
                UserSpace.activate(child)
                let ok = UserSpace.read(source + offset, n) { data in
                    for i in 0..<data.count { buffer[i] = data[i] }
                    return true
                }
                UserSpace.activate(parent)
                guard ok == true, UserSpace.write(destination + offset, n, { out in
                    for i in 0..<out.count { out[i] = buffer[i] }
                }) else { return .error(14) }
            }
            offset += n
        }
        return UserSpace.write(address + 24, 8) { $0.put(0, offset) } ? .value(0) : .error(14)
    }

    // FreeBSD's legacy PT_READ_{I,D}/PT_WRITE_{I,D} move exactly one int,
    // including an unaligned word crossing a page boundary. A short child
    // transfer is ENOMEM; the tracer's address space is restored on every
    // path before returning to the syscall dispatcher.
    static func transferWord(_ address: UInt64, data: UInt64, writing: Bool,
                             child: Int, parent: Int) -> ResultCode {
        guard address <= UInt64.max - 4 else { return .error(12) }
        var value: UInt64 = 0
        var offset: UInt64 = 0
        while offset < 4 {
            let start = offset
            let count = min(4 - start, 4096 - ((address + start) & 4095))
            UserSpace.activate(child)
            if writing {
                let wrote = UserSpace.debugWrite(address + start, count) { out in
                    for i in 0..<out.count {
                        out[i] = UInt8(truncatingIfNeeded: data >> ((start + UInt64(i)) * 8))
                    }
                }
                UserSpace.activate(parent)
                guard wrote else { return .error(12) }
            } else {
                let read = UserSpace.read(address + start, count) { bytes in
                    var part: UInt64 = 0
                    for i in 0..<bytes.count {
                        part |= UInt64(bytes[i]) << (UInt64(i) * 8)
                    }
                    return part
                }
                UserSpace.activate(parent)
                guard let read else { return .error(12) }
                value |= read << (start * 8)
            }
            offset += count
        }
        return .value(writing ? 0 : value)
    }
}
