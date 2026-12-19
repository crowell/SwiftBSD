// FreeBSD 15.2 machine/reg.h records for stopped ptrace children. Keep the
// debugger's user pointer in the tracer's address space; only the validated
// saved UserFrame belongs to the child. The signal frame visitors provide the
// same GPR and SIMD register mapping used by sigreturn and getcontext.
enum ChildRegisters {
    static func get(_ request: UInt64, address: UInt64, frame: UserFrame) -> ResultCode {
        var saved = frame
        #if arch(arm64)
        if request == 33 { // PT_GETREGS: struct reg, 34 64-bit words.
            return UserSpace.write(address, 272) { out in
                out.update(repeating: 0)
                SignalFrame.registers(&saved, fp: false) { value, offset in
                    out.put(offset - 16, value)
                }
                out.put(264, saved.pstate)
            } ? .value(0) : .error(14)
        }
        if request == 35 { // PT_GETFPREGS: 32 q registers, FPSR, FPCR.
            return UserSpace.write(address, 528) { out in
                out.update(repeating: 0)
                SignalFrame.registers(&saved, fp: true) { value, offset in
                    if offset >= 288 { out.put(offset - 288, value) }
                }
                out.put(512, saved.fpsr, width: 4)
                out.put(516, saved.fpcr, width: 4)
            } ? .value(0) : .error(14)
        }
        #else
        if request == 33 { // PT_GETREGS: amd64 struct reg, 176 bytes.
            return UserSpace.write(address, 176) { out in
                out.update(repeating: 0)
                out.put(0, saved.x12)  // r15
                out.put(8, saved.x11)  // r14
                out.put(16, saved.x10) // r13
                out.put(24, saved.x9)  // r12
                out.put(32, saved.x14) // r11
                out.put(40, saved.x3)  // r10
                out.put(48, saved.x5)  // r9
                out.put(56, saved.x4)  // r8
                out.put(64, saved.x0)  // rdi
                out.put(72, saved.x1)  // rsi
                out.put(80, saved.x7)  // rbp
                out.put(88, saved.x6)  // rbx
                out.put(96, saved.x2)  // rdx
                out.put(104, saved.x13) // rcx
                out.put(112, saved.x8) // rax
                out.put(136, saved.pc) // rip
                // Report FreeBSD's GUCODE_SEL selector.  SwiftBSD's GDT
                // uses a different physical slot, but ptrace is an ABI:
                // GDB selects its amd64 target from r_cs == 0x43.
                out.put(144, 0x43)     // FreeBSD user CS
                out.put(152, saved.pstate & 0x0dd5 | 0x202)
                out.put(160, saved.sp) // rsp
                out.put(168, 0x3b)     // FreeBSD user SS
            } ? .value(0) : .error(14)
        }
        if request == 35 { // PT_GETFPREGS: FreeBSD's 512-byte FXSAVE image.
            return UserSpace.write(address, 512) { out in
                out.update(repeating: 0)
                SignalFrame.registers(&saved, fp: true) { value, offset in
                    if offset >= 240 { out.put(offset - 240, value) }
                }
                if saved.fpcr == 0 {
                    out.put(0, 0x037f, width: 2)
                    out.put(24, 0x1f80, width: 4)
                }
            } ? .value(0) : .error(14)
        }
        #endif
        return .error(45)
    }

    static func set(_ request: UInt64, address: UInt64, frame: inout UserFrame) -> ResultCode {
        #if arch(arm64)
        if request == 34 { // PT_SETREGS
            guard UserSpace.read(address, 272, { input in
                SignalFrame.registers(&frame, fp: false) { value, offset in
                    value = input.littleWord(at: offset - 16)
                }
                // FreeBSD PSR_SETTABLE_64 includes NZCV and SPSR.SS.
                // run_user derives this CPU's MDSCR.SS from the saved bit.
                frame.pstate = frame.pstate & ~UInt64(0xf020_0000) |
                    input.littleWord(at: 264) & 0xf020_0000
                return true
            }) == true else { return .error(14) }
            return .value(0)
        }
        if request == 36 { // PT_SETFPREGS
            guard UserSpace.read(address, 528, { input in
                SignalFrame.registers(&frame, fp: true) { value, offset in
                    if offset >= 288 { value = input.littleWord(at: offset - 288) }
                }
                frame.fpsr = input.littleWord(at: 512) & 0xffff_ffff
                frame.fpcr = input.littleWord(at: 516) & 0xffff_ffff
                return true
            }) == true else { return .error(14) }
            return .value(0)
        }
        #else
        if request == 34 { // PT_SETREGS
            return UserSpace.read(address, 176) { input -> ResultCode in
                let flags = input.littleWord(at: 152)
                guard input.littleWord(at: 144) == 0x43,
                      input.littleWord(at: 168) == 0x3b,
                      flags & 0x202 == 0x202,
                      flags & ~UInt64(0x0fd7) == 0 else { return .error(22) }
                frame.x12 = input.littleWord(at: 0)
                frame.x11 = input.littleWord(at: 8)
                frame.x10 = input.littleWord(at: 16)
                frame.x9 = input.littleWord(at: 24)
                frame.x14 = input.littleWord(at: 32)
                frame.x3 = input.littleWord(at: 40)
                frame.x5 = input.littleWord(at: 48)
                frame.x4 = input.littleWord(at: 56)
                frame.x0 = input.littleWord(at: 64)
                frame.x1 = input.littleWord(at: 72)
                frame.x7 = input.littleWord(at: 80)
                frame.x6 = input.littleWord(at: 88)
                frame.x2 = input.littleWord(at: 96)
                frame.x13 = input.littleWord(at: 104)
                frame.x8 = input.littleWord(at: 112)
                frame.pc = input.littleWord(at: 136)
                frame.sp = input.littleWord(at: 160)
                frame.pstate = frame.pstate & ~UInt64(0x0dd5) | flags & 0x0dd5
                return .value(0)
            } ?? .error(14)
        }
        if request == 36 { // PT_SETFPREGS
            guard UserSpace.read(address, 512, { input in
                SignalFrame.registers(&frame, fp: true) { value, offset in
                    if offset >= 240 { value = input.littleWord(at: offset - 240) }
                }
                frame.fpcr = 1 // FXSAVE state is now supplied by the tracer.
                return true
            }) == true else { return .error(14) }
            return .value(0)
        }
        #endif
        return .error(45)
    }
}
