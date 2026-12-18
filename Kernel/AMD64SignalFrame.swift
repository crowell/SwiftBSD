#if arch(x86_64) || TEST_AMD64_SIGNAL
// amd64 saves floating point status in FXSAVE. Reuse the otherwise
// unused FPSR word at offset 288 for the per-thread user GS base.
extension UserFrame {
    var gsBase: UInt64 {
        get { fpsr }
        set { fpsr = newValue }
    }
}

// FreeBSD 15.2 x86/sigframe.h, x86/ucontext.h and sys/_ucontext.h.
// The handler pointer is followed by an aligned ucontext_t and siginfo_t.
// Register offsets below are relative to ucontext_t, as passed to sigreturn.
enum SignalFrame {
    private static let context = 16
    static let copySize: UInt64 = 816 // offsetof(ucontext_t, uc_link)
    static let contextSize = 880
    private static let info = context + contextSize
    private static let frameSize = UInt64(info + 80)
    private static let userFlags: UInt64 = 0x0cd5 // arithmetic flags and DF, as in switch.S

    // Use the same mapping for copyin and copyout. A timer can interrupt
    // with live RCX and R11. FXSAVE64 bytes 416...511 are reserved or software-only.
    private static func registers(_ r: inout UserFrame, fp: Bool,
                                  _ visit: (inout UInt64, Int) -> Void) {
        visit(&r.x0, 24)  // rdi
        visit(&r.x1, 32)  // rsi
        visit(&r.x2, 40)  // rdx
        visit(&r.x13, 48) // rcx
        visit(&r.x4, 56)  // r8
        visit(&r.x5, 64)  // r9
        visit(&r.x8, 72)  // rax
        visit(&r.x6, 80)  // rbx
        visit(&r.x7, 88)  // rbp
        visit(&r.x3, 96)  // r10
        visit(&r.x14, 104) // r11
        visit(&r.x9, 112) // r12
        visit(&r.x10, 120)
        visit(&r.x11, 128)
        visit(&r.x12, 136)
        guard fp else { return }
        var offset = 240
        func word(_ value: inout UInt64) {
            visit(&value, offset)
            offset += 8
        }
        word(&r.vectors.0); word(&r.vectors.1); word(&r.vectors.2); word(&r.vectors.3)
        word(&r.vectors.4); word(&r.vectors.5); word(&r.vectors.6); word(&r.vectors.7)
        word(&r.vectors.8); word(&r.vectors.9); word(&r.vectors.10); word(&r.vectors.11)
        word(&r.vectors.12); word(&r.vectors.13); word(&r.vectors.14); word(&r.vectors.15)
        word(&r.vectors.16); word(&r.vectors.17); word(&r.vectors.18); word(&r.vectors.19)
        word(&r.vectors.20); word(&r.vectors.21); word(&r.vectors.22); word(&r.vectors.23)
        word(&r.vectors.24); word(&r.vectors.25); word(&r.vectors.26); word(&r.vectors.27)
        word(&r.vectors.28); word(&r.vectors.29); word(&r.vectors.30); word(&r.vectors.31)
        word(&r.vectors.32); word(&r.vectors.33); word(&r.vectors.34); word(&r.vectors.35)
        word(&r.vectors.36); word(&r.vectors.37); word(&r.vectors.38); word(&r.vectors.39)
        word(&r.vectors.40); word(&r.vectors.41); word(&r.vectors.42); word(&r.vectors.43)
        word(&r.vectors.44); word(&r.vectors.45); word(&r.vectors.46); word(&r.vectors.47)
        word(&r.vectors.48); word(&r.vectors.49); word(&r.vectors.50); word(&r.vectors.51)
    }

    private static func encode(_ r: inout UserFrame, in bytes: inout MutableSpan<UInt8>, at base: Int,
                               maskLo: UInt64, maskHi: UInt64, onStack: Bool, clearReturn: Bool) {
        bytes.storeWord(maskLo, at: base)
        bytes.storeWord(maskHi, at: base + 8)
        bytes.storeWord(onStack ? 1 : 0, at: base + 16) // mc_onstack
        registers(&r, fp: r.fpcr != 0) { bytes.storeWord($0, at: base + $1) }
        bytes.storeWord(0x001b_001b_0000_0003, at: base + 160) // DS, ES, HASSEGS | HASBASES
        bytes.storeWord(r.pc, at: base + 176)
        bytes.storeWord(0x23, at: base + 184) // user CS
        if clearReturn {
            bytes.storeWord(0, at: base + 40) // rdx
            bytes.storeWord(0, at: base + 72) // rax
        }
        let state = r.pstate & userFlags | 2
        bytes.storeWord(clearReturn ? state & ~1 : state, at: base + 192)
        bytes.storeWord(r.sp, at: base + 200)
        bytes.storeWord(0x1b, at: base + 208) // user SS
        bytes.storeWord(800, at: base + 216)  // sizeof(mcontext_t)
        bytes.storeWord(0x10002, at: base + 224) // _MC_FPFMT_XMM
        bytes.storeWord(r.fpcr == 0 ? 0x20000 : 0x20002, at: base + 232)
        bytes.storeWord(r.tls, at: base + 752) // mc_fsbase
        bytes.storeWord(r.gsBase, at: base + 760) // mc_gsbase
    }

    // getcontext and swapcontext resume as successful calls. Leave uc_link
    // and all following fields under the control of the userland caller.
    static func capture(_ r: inout UserFrame, address: UInt64, maskLo: UInt64,
                        maskHi: UInt64, onStack: Bool) -> Bool {
        UserSpace.write(address, copySize) { bytes in
            bytes.update(repeating: 0)
            encode(&r, in: &bytes, at: 0, maskLo: maskLo, maskHi: maskHi,
                   onStack: onStack, clearReturn: true)
        }
    }

    static func deliver(_ r: inout UserFrame, handler: UInt64, signal: UInt64,
                        maskLo: UInt64, maskHi: UInt64, trampoline: UInt64,
                        stack: (base: UInt64, size: UInt64, flags: UInt64) = (0, 0, 4),
                        alternateTop: UInt64? = nil, origin: UInt64 = 0,
                        uid: UInt64 = 0, value: UInt64 = 0, timer: UInt64 = 0,
                        faultAddress: UInt64 = 0) -> Bool {
        // Keep the interrupted function's red zone intact and leave room
        // below the aligned frame for the trampoline's CALL return address.
        let top = alternateTop ?? r.sp
        let redZone: UInt64 = alternateTop == nil ? 128 : 0
        guard signal > 0, signal <= 128, top >= redZone + frameSize + 16,
              UserSpace.executable(handler), UserSpace.executable(trampoline) else { return false }
        let frame = (top - redZone - frameSize) & ~UInt64(15)
        if (alternateTop != nil || stack.flags == 1) && frame - 8 < stack.base { return false }
        guard UserSpace.accessible(frame - 8, 8, writing: true),
              UserSpace.write(frame, frameSize, { bytes in
            bytes.update(repeating: 0)
            bytes.storeWord(handler, at: 0)
            bytes.storeWord(signal, at: info)
            bytes.storeWord(origin, at: info + 8) // si_code and si_pid
            bytes.storeWord(faultAddress, at: info + 24) // si_addr
            bytes.storeWord(uid, at: info + 16)
            bytes.storeWord(value, at: info + 32)
            bytes.storeWord(timer, at: info + 40)
            encode(&r, in: &bytes, at: context, maskLo: maskLo, maskHi: maskHi,
                   onStack: stack.flags == 1, clearReturn: false)
            bytes.storeWord(stack.base, at: context + 824) // uc_stack
            bytes.storeWord(stack.size, at: context + 832)
            bytes.storeWord(stack.flags, at: context + 840)
        }) else { return false }
        r.x0 = signal
        r.x1 = frame + UInt64(info)
        r.x2 = frame + UInt64(context)
        r.pc = trampoline
        r.sp = frame
        r.pstate = r.pstate & (userFlags & ~0x400) | 2 // C entry with DF clear
        r.fpcr = 0 // switch.S initializes a fresh x87/SSE environment
        r.vectors = UserFrame().vectors
        return true
    }

    static func restore(_ r: inout UserFrame, address: UInt64, signal: Bool = true) -> (UInt64, UInt64)? {
        guard address & 15 == 0 else { return nil }
        return UserSpace.read(address, signal ? UInt64(contextSize) : copySize) { bytes -> (UInt64, UInt64)? in
            let segments = bytes.littleWord(at: 160)
            let flags = segments & 0xffff_ffff
            let pc = bytes.littleWord(at: 176)
            let state = bytes.littleWord(at: 192)
            let sp = bytes.littleWord(at: 200)
            let owned = bytes.littleWord(at: 232)
            let tls = flags & 2 != 0 ? bytes.littleWord(at: 752) : r.tls
            let gs = flags & 2 != 0 ? bytes.littleWord(at: 760) : r.gsBase
            // The switch stub installs fixed user data segments and null
            // FS/GS selectors. Both bases can vary with the calling thread.
            if flags & 1 != 0 {
                guard segments >> 32 == 0x001b_001b, bytes.littleWord(at: 144) >> 32 == 0
                else { return nil }
            }
            // Reject unsupported XSAVE state and privileged or noncanonical
            // returns before touching registers used by WRMSR and IRETQ.
            guard flags & ~3 == 0, bytes.littleWord(at: 216) == 800,
                  bytes.littleWord(at: 184) == 0x23, bytes.littleWord(at: 208) == 0x1b,
                  state & ~userFlags == 2, UserSpace.executable(pc),
                  sp >= 8, UserSpace.accessible(sp - 8, 8, writing: true),
                  UserSpace.addressRange(tls, 1), UserSpace.addressRange(gs, 1),
                  bytes.littleWord(at: 768) == 0, bytes.littleWord(at: 776) == 0,
                  bytes.littleWord(at: 784) == 0,
                  bytes.littleWord(at: 224) == 0x10002, (0x20000...0x20002).contains(owned)
            else { return nil }

            // FXRSTOR runs in ring 0. Trust only the mask from the CPU's
            // FXSAVE on syscall entry, with Intel's fallback for a zero mask.
            let mask = (r.vectors.3 >> 32) & 0xffff
            let mxcsr = bytes.littleWord(at: 264) & 0xffff_ffff
            let fp = owned != 0x20000
            guard !fp || mxcsr & ~(mask == 0 ? 0xffbf : mask) == 0 else { return nil }
            r.vectors = UserFrame().vectors
            registers(&r, fp: fp) { $0 = bytes.littleWord(at: $1) }
            r.fpcr = fp ? 1 : 0
            if fp { r.vectors.3 = (mask << 32) | mxcsr }
            r.pc = pc
            r.sp = sp
            r.pstate = state
            r.tls = tls
            r.gsBase = gs
            return (bytes.littleWord(at: 0), bytes.littleWord(at: 8))
        } ?? nil
    }
}
#endif
