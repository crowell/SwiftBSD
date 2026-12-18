#if arch(arm64) || TEST_ARM64_SIGNAL
// FreeBSD 15.2 machine/frame.h and machine/ucontext.h. The signal frame
// starts with siginfo_t, then ucontext_t. All field offsets below are
// relative to ucontext_t except the leading siginfo and final extension.
enum SignalFrame {
    private static let infoSize = 80
    static let copySize: UInt64 = 896 // offsetof(ucontext_t, uc_link)
    static let contextSize = 960
    private static let stackBytes: UInt64 = 1056 // frame + pad + ARM64_CTX_END
    private static let endContext: UInt64 = 0x0000_0008_a5a5_a5a5
    private static let nzcv: UInt64 = 0xf000_0000
    #if hasFeature(Embedded)
    private static let savedState = nzcv | (arm64_has_bti() != 0 ? 0xc00 : 0)
    #else
    private static let savedState = nzcv | 0xc00
    #endif

    // The C frame exposes vectors as a tuple. Visit the named fields in ABI
    // order in both directions, keeping TLS, FAR and all padding private.
    private static func registers(_ r: inout UserFrame, fp: Bool,
                                  _ visit: (inout UInt64, Int) -> Void) {
        var offset = 16
        func word(_ value: inout UInt64) {
            visit(&value, offset)
            offset += 8
        }
        word(&r.x0); word(&r.x1); word(&r.x2); word(&r.x3); word(&r.x4)
        word(&r.x5); word(&r.x6); word(&r.x7); word(&r.x8); word(&r.x9)
        word(&r.x10); word(&r.x11); word(&r.x12); word(&r.x13); word(&r.x14)
        word(&r.x15); word(&r.x16); word(&r.x17); word(&r.x18); word(&r.x19)
        word(&r.x20); word(&r.x21); word(&r.x22); word(&r.x23); word(&r.x24)
        word(&r.x25); word(&r.x26); word(&r.x27); word(&r.x28); word(&r.x29)
        word(&r.x30); word(&r.sp); word(&r.pc)
        guard fp else { return }
        offset = 288 // skip gp_spsr, which needs separate validation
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
        word(&r.vectors.52); word(&r.vectors.53); word(&r.vectors.54); word(&r.vectors.55)
        word(&r.vectors.56); word(&r.vectors.57); word(&r.vectors.58); word(&r.vectors.59)
        word(&r.vectors.60); word(&r.vectors.61); word(&r.vectors.62); word(&r.vectors.63)
    }

    private static func encode(_ r: inout UserFrame, in bytes: inout MutableSpan<UInt8>, at base: Int,
                               maskLo: UInt64, maskHi: UInt64, onStack: Bool, clearReturn: Bool) {
        bytes.storeWord(maskLo, at: base)
        bytes.storeWord(maskHi, at: base + 8)
        registers(&r, fp: true) { bytes.storeWord($0, at: base + $1) }
        if clearReturn { bytes.storeWord(0, at: base + 16) } // x0
        let state = r.pstate & savedState
        bytes.storeWord(clearReturn ? state & ~(1 << 29) : state, at: base + 280)
        bytes.storeWord((r.fpsr & 0xffff_ffff) | (r.fpcr << 32), at: base + 800)
        bytes.storeWord(1, at: base + 808) // PCB_FP_STARTED
        bytes.storeWord(1, at: base + 816) // _MC_FP_VALID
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
        let top = (alternateTop ?? r.sp) & ~UInt64(15)
        guard signal > 0, signal <= 128, top >= stackBytes, r.sp & 15 == 0,
              handler & 3 == 0, trampoline & 3 == 0,
              UserSpace.executable(handler), UserSpace.executable(trampoline) else { return false }
        let frame = top - stackBytes
        if (alternateTop != nil || stack.flags == 1) && frame < stack.base { return false }
        guard UserSpace.write(frame, stackBytes, { bytes in
            bytes.update(repeating: 0)
            bytes.storeWord(signal, at: 0)
            bytes.storeWord(origin, at: 8) // si_code and si_pid
            bytes.storeWord(faultAddress, at: 24) // si_addr
            bytes.storeWord(uid, at: 16)
            bytes.storeWord(value, at: 32)
            bytes.storeWord(timer, at: 40)
            encode(&r, in: &bytes, at: infoSize, maskLo: maskLo, maskHi: maskHi,
                   onStack: stack.flags == 1, clearReturn: false)
            bytes.storeWord(top - 8, at: infoSize + 824) // mc_ptr
            bytes.storeWord(stack.base, at: infoSize + 904) // uc_stack
            bytes.storeWord(stack.size, at: infoSize + 912)
            bytes.storeWord(stack.flags, at: infoSize + 920)
            bytes.storeWord(endContext, at: bytes.count - 8)
        }) else { return false }
        r.x0 = signal
        r.x1 = frame
        r.x2 = frame + UInt64(infoSize)
        r.x8 = handler
        r.sp = frame
        r.pc = trampoline
        r.pstate &= nzcv
        return true
    }

    static func restore(_ r: inout UserFrame, address: UInt64, signal: Bool = true) -> (UInt64, UInt64)? {
        guard address & 15 == 0 else { return nil }
        return UserSpace.read(address, signal ? UInt64(contextSize) : copySize) { bytes -> (UInt64, UInt64)? in
            let sp = bytes.littleWord(at: 264)
            let pc = bytes.littleWord(at: 272)
            let pstate = bytes.littleWord(at: 280)
            let flags = bytes.littleWord(at: 816) & 0xffff_ffff
            let extra = bytes.littleWord(at: 824)
            // Validate the whole context before changing any live register.
            // EL0t only. The switch stub independently masks SPSR_EL1.
            guard pstate & ~savedState == 0, flags <= 1,
                  sp >= 16, sp & 15 == 0, UserSpace.accessible(sp - 16, 16, writing: true),
                  pc & 3 == 0, UserSpace.executable(pc) else { return nil }
            let packed = bytes.littleWord(at: 800)
            // Reject reserved FPCR/FPSR bits and unsupported saved FP state.
            if flags == 1 {
                guard packed & ~0x07ff_9f07_f800_009f == 0,
                      bytes.littleWord(at: 808) & ~1 == 0 else { return nil }
            }
            if extra != 0 {
                guard UserSpace.read(extra, 8, { $0.littleWord(at: 0) }) == endContext else { return nil }
            }
            registers(&r, fp: flags == 1) { $0 = bytes.littleWord(at: $1) }
            r.pstate = pstate & savedState
            if flags == 1 {
                r.fpsr = packed & 0xffff_ffff
                r.fpcr = packed >> 32
            }
            return (bytes.littleWord(at: 0), bytes.littleWord(at: 8))
        } ?? nil
    }
}
#endif
