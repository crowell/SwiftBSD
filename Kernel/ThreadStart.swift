// FreeBSD sys/thr.h, LP64. Snapshot parameters before any child or parent
// ID store. The user may put the two outputs at the very same address.
enum ThreadStart {
    static func store(_ tid: UInt64, at address: UInt64) -> Bool {
        UserSpace.write(address, 8) { $0.storeWord(tid, at: 0) }
    }

    static func prepare(_ r: UserFrame, tid: UInt64, frame: inout UserFrame) -> ResultCode {
        let size = r.x1 & 0xffff_ffff
        guard size >= 48, size <= 104 else { return .error(22) }
        var args = InlineArray<10, UInt64>(repeating: 0)
        guard UserSpace.read(r.x0, size, { bytes in
            for i in 0..<min(args.count, bytes.count / 8) { args[i] = bytes.littleWord(at: i * 8) }
            if bytes.count >= 68 { args[8] = UInt64(bytes[64]) | UInt64(bytes[65]) << 8 |
                UInt64(bytes[66]) << 16 | UInt64(bytes[67]) << 24 }
            return true
        }) == true else { return .error(14) }
        // Explicit scheduling policies and kernel-suspended starts need
        // different semantics. libthr implements its own suspended start.
        guard args[8] & ~6 == 0, args[9] == 0 else { return .error(45) }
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
