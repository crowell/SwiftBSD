// FreeBSD sys/thr.h, LP64. Snapshot parameters before any child or parent
// ID store. The user may put the two outputs at the very same address.
enum ThreadStart {
    static func store(_ tid: UInt64, at address: UInt64) -> Bool {
        UserSpace.write(address, 8) { $0.storeWord(tid, at: 0) }
    }

    static func prepare(_ r: UserFrame, tid: UInt64, uid: UInt64, frame: inout UserFrame,
                        scheduling: inout ProcessResources.Priority, timerOnline: Bool) -> ResultCode {
        if r.x8 == 430 { // thr_create(ucontext_t *, long *, int)
            guard UInt32(truncatingIfNeeded: r.x2) == 0 else { return .error(45) }
            // As in kern_thr.c, copy the parent first, then set only the
            // machine context. The mask comes from the parent thread.
            var child = r
            guard SignalFrame.restore(&child, address: r.x0) != nil else {
                return .error(UserSpace.accessible(r.x0, UInt64(SignalFrame.contextSize)) ? 22 : 14)
            }
            // A TID output may alias the supplied context.
            if r.x1 != 0 && !store(tid, at: r.x1) { return .error(14) }
            frame = child
            return .value(0)
        }
        let size = r.x1 & 0xffff_ffff
        guard size >= 48, size <= 104 else { return .error(22) }
        var args = InlineArray<10, UInt64>(repeating: 0)
        guard UserSpace.read(r.x0, size, { bytes in
            // FreeBSD zero-fills the tail of a short thr_param, including
            // the high bytes of a partially supplied pointer or flag word.
            for i in 0..<min(args.count * 8, bytes.count) {
                args[i / 8] |= UInt64(bytes[i]) << ((i % 8) * 8)
            }
            return true
        }) == true else { return .error(14) }
        let flags = args[8] & 0xffff_ffff // four padding bytes before rtp
        guard flags & ~7 == 0 else { return .error(22) }
        guard flags & 1 == 0 else { return .error(45) } // THR_SUSPENDED
        if args[9] != 0 {
            guard let rtp = UserSpace.read(args[9], 4, { bytes in
                (UInt16(bytes[0]) | UInt16(bytes[1]) << 8, UInt16(bytes[2]) | UInt16(bytes[3]) << 8)
            }) else { return .error(14) }
            switch rtp.0 {
            // FreeBSD kern_thr.c ignores rtp.prio when both parent and
            // child are timesharing. Scheduler inherits the caller's value.
            case 3:
                if scheduling.realtime { scheduling = .init(value: 0) }
            case 2, 10: // RTP_PRIO_REALTIME, RTP_PRIO_FIFO
                guard uid == 0 else { return .error(1) }
                guard rtp.1 <= 31 else { return .error(22) }
                guard timerOnline else { return .error(45) }
                scheduling = .init(kind: rtp.0 == 2 ? .roundRobin : .fifo, value: UInt8(rtp.1))
            default: return .error(22)
            }
        }
        let stack = args[2], length = args[3]
        let (top, overflow) = stack.addingReportingOverflow(length)
        let aligned = top & ~UInt64(15)
        guard !overflow, aligned >= stack, aligned - stack >= 16,
              UserSpace.executable(args[0]), UserSpace.accessible(aligned - 16, 16, writing: true),
              args[4] == 0 || UserSpace.accessible(args[4], max(1, args[5])) else { return .error(14) }
        for i in 6...7 where args[i] != 0 {
            guard UserSpace.accessible(args[i], 8, writing: true) else { return .error(14) }
        }
        frame = UserFrame()
        frame.pc = args[0]
        frame.x0 = args[1]
        frame.tls = args[4]
        #if arch(x86_64)
        // FreeBSD copies the parent's PCB, then replaces only FSBASE
        // with the new thread's TLS base.
        frame.gsBase = r.gsBase
        frame.sp = aligned - 8
        frame.pstate = 2
        guard store(0, at: frame.sp) else { return .error(14) }
        #else
        frame.sp = aligned
        #endif
        for i in 6...7 where args[i] != 0 {
            if !store(tid, at: args[i]) { return .error(14) }
        }
        return .value(0)
    }
}
