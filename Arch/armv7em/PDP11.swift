// PDP-11 user instructions. The kernel owns the guest address spaces,
// syscall ABI and instruction quota. Memory operands never hold host pointers.
private struct PDP11 {
    var r = InlineArray<8, UInt16>(repeating: 0)
    var cc: UInt16 = 0 // NZVC in bits 3..0

    private func load(_ address: UInt16, _ kind: UInt32 = 1) -> UInt16 {
        UInt16(truncatingIfNeeded: pdp_load(UInt32(address), kind))
    }

    private mutating func fetch() -> UInt16 {
        let pc = r[7]
        r[7] &+= 2
        return load(pc, 3)
    }

    private mutating func push(_ x: UInt16) {
        r[6] &-= 2
        pdp_store(UInt32(r[6]), UInt32(x), 1)
    }

    private mutating func pop() -> UInt16 {
        let address = r[6]
        r[6] &+= 2
        return load(address)
    }

    // Registers use tag 4. Other tags match the software MMU's selectors.
    // Resolve each address once, including auto increments on RMW operands.
    private struct Operand {
        let address: UInt16
        let kind: UInt32
    }

    private mutating func operand(_ spec: UInt16, _ byte: Bool = false, _ long: Bool = false) -> Operand {
        let n = Int(spec & 7), mode = (spec >> 3) & 7
        var address = r[n]
        let step: UInt16 = mode & 1 != 0 ? 2 : long ? 4 : byte && n < 6 ? 1 : 2
        var space: UInt32 = 0
        switch mode {
        case 0: return Operand(address: spec & 7, kind: 4)
        case 2, 3:
            r[n] &+= step
            if n == 7 { space = 2 } // immediate or absolute pointer
        case 4, 5:
            r[n] &-= step
            address = r[n]
        case 6, 7:
            let displacement = fetch()
            address = r[n] &+ displacement // PC after extension word
        default: break
        }
        if mode == 3 || mode == 5 || mode == 7 {
            address = load(address, space + 1)
            space = 0
        }
        return Operand(address: address, kind: space + (byte ? 0 : 1))
    }

    private func read(_ op: Operand, _ mask: UInt16 = 0xffff) -> UInt16 {
        if op.kind == 4 { return r[Int(op.address)] & mask }
        return load(op.address, op.kind) & mask
    }

    private mutating func write(_ op: Operand, _ value: UInt16, _ mask: UInt16 = 0xffff) {
        if op.kind == 4 {
            let i = Int(op.address)
            r[i] = (r[i] & ~mask) | (value & mask)
        } else {
            pdp_store(UInt32(op.address), UInt32(value & mask), op.kind)
        }
    }

    private func nz(_ x: UInt16, _ mask: UInt16 = 0xffff) -> UInt16 {
        x & mask == 0 ? 4 : x & mask > (mask >> 1) ? 8 : 0
    }

    private func flag(_ overflow: Bool, _ carry: Bool) -> UInt16 {
        (overflow ? 2 : 0) | (carry ? 1 : 0)
    }

    private mutating func branch(_ w: UInt16) {
        let n = cc & 8 != 0, z = cc & 4 != 0, v = cc & 2 != 0, c = cc & 1 != 0
        let take: Bool
        switch w >> 8 {
        case 1: take = true
        case 2: take = !z
        case 3: take = z
        case 4: take = n == v
        case 5: take = n != v
        case 6: take = !z && n == v
        case 7: take = z || n != v
        case 128: take = !n
        case 129: take = n
        case 130: take = !c && !z
        case 131: take = c || z
        case 132: take = !v
        case 133: take = v
        case 134: take = !c
        default: take = c
        }
        if take {
            let displacement = Int16(Int8(truncatingIfNeeded: w)) << 1
            r[7] &+= UInt16(bitPattern: displacement)
        }
    }

    private mutating func binary(_ w: UInt16) {
        let op = w >> 12
        let byte = op >= 9 && op <= 13
        let mask: UInt16 = byte ? 255 : 65535
        let src = operand(w >> 6, byte)
        let a = read(src, mask)
        let dst = operand(w, byte)
        if op == 1 || op == 9 { // MOV, MOVB sign extends register destinations
            cc = nz(a, mask) | (cc & 1)
            write(dst, byte && a >= 128 ? a | 0xff00 : a, dst.kind == 4 ? 0xffff : mask)
            return
        }
        let b = read(dst, mask)
        let result: UInt16
        switch op {
        case 2, 10, 14: // CMP, CMPB subtract destination from source. SUB reverses it.
            let x = op == 14 ? b : a, y = op == 14 ? a : b
            result = x &- y
            let sign: UInt16 = byte ? 0x80 : 0x8000
            cc = nz(result, mask) | flag((x ^ y) & (x ^ result) & sign != 0, x < y)
            if op != 14 { return }
        case 6: // ADD
            result = b &+ a
            cc = nz(result) | flag(~(a ^ b) & (a ^ result) & 0x8000 != 0, result < b)
        default:
            switch op & 7 {
            case 3: result = b & a
            case 4: result = b & ~a
            default: result = b | a
            }
            cc = nz(result, mask) | (cc & 1)
            if op & 7 == 3 { return } // BIT
        }
        write(dst, result, mask)
    }

    private mutating func unary(_ w: UInt16) {
        let byte = w & 0x8000 != 0
        let mask: UInt16 = byte ? 255 : 65535
        let sign: UInt16 = byte ? 128 : 32768
        let op = (w >> 6) & 15, dst = operand(w, byte)
        let result: UInt16
        var bits = cc & 1
        let x = op == 8 ? 0 : read(dst, mask)
        switch op {
        case 8: result = 0; bits = 0 // CLR
        case 9: result = ~x; bits = 1 // COM
        case 10, 11: // INC, DEC
            result = op == 10 ? x &+ 1 : x &- 1
            if (op == 10 ? result : x) == sign { bits |= 2 }
        case 12: // NEG
            result = 0 &- x
            bits = flag(x == sign, x != 0)
        case 13: // ADC
            result = x &+ bits
            bits = flag(bits != 0 && result == sign, bits != 0 && x == mask)
        case 14: // SBC
            result = x &- bits
            bits = flag(bits != 0 && x == sign, bits != 0 && x == 0)
        case 15: cc = nz(x, mask); return // TST
        default: // ROR, ROL, ASR, ASL
            let carry: Bool
            if op & 1 == 0 {
                carry = x & 1 != 0
                result = x >> 1 | (op == 0 ? (bits != 0 ? sign : 0) : x & sign)
            } else {
                carry = x & sign != 0
                result = x << 1 | (op == 1 ? bits : 0)
            }
            bits = flag(carry != (result & sign != 0), carry)
        }
        cc = nz(result, mask) | bits
        write(dst, result, mask)
    }

    private mutating func extended(_ w: UInt16) -> Bool {
        let i = Int((w >> 6) & 7), j = i | 1, op = (w >> 9) & 7
        if op == 7 { // SOB
            r[i] &-= 1
            if r[i] != 0 { r[7] &-= 2 * (w & 63) }
            return true
        }
        if op > 4 { return false }
        let arg = operand(w)
        let x = read(arg)
        let pair = UInt32(r[i]) << 16 | UInt32(r[j])
        switch op {
        case 0: // MUL
            let product = Int32(Int16(bitPattern: r[i])) * Int32(Int16(bitPattern: x))
            r[i] = UInt16(truncatingIfNeeded: product >> 16)
            r[j] = UInt16(truncatingIfNeeded: product)
            cc = (product == 0 ? 4 : product < 0 ? 8 : 0)
            if product < -32768 || product > 32767 { cc |= 1 }
        case 1: // DIV
            let dividend = Int32(bitPattern: pair), divisor = Int32(Int16(bitPattern: x))
            if divisor == 0 { cc = 7; return true }
            if dividend == Int32.min && divisor == -1 { cc = 2; return true }
            let q = dividend / divisor
            if q < -32768 || q > 32767 { cc = q < 0 ? 10 : 2; return true }
            r[i] = UInt16(truncatingIfNeeded: q)
            r[j] = UInt16(truncatingIfNeeded: dividend % divisor)
            cc = nz(r[i])
        case 2, 3: // ASH, ASHC, signed six-bit count
            let count = Int(Int16(bitPattern: x << 10) >> 10)
            var value = op == 2 ? UInt32(r[i]) << 16 : pair
            var overflow = false, carry = false
            if count < 0 {
                let shift = -count
                let bit = op == 2 ? min(31, 15 + shift) : shift - 1
                carry = value & (1 << bit) != 0
                value = UInt32(bitPattern: Int32(bitPattern: value) >> shift)
                if op == 2 { value &= 0xffff0000 }
            } else {
                for _ in 0..<count {
                    carry = value >> 31 != 0
                    value <<= 1
                    if carry != (value >> 31 != 0) { overflow = true }
                }
            }
            r[i] = UInt16(value >> 16)
            if op == 3 { r[j] = UInt16(truncatingIfNeeded: value) }
            cc = (value == 0 ? 4 : value >> 31 != 0 ? 8 : 0) | flag(overflow, carry)
        default: // XOR
            let result = r[i] ^ x
            write(arg, result)
            cc = nz(result) | (cc & 1)
        }
        return true
    }

    // The C long-division and remainder routines use the FP11 in long
    // integer mode. Each accumulator holds an integer and a signed Q1.31 remainder.
    // Unsupported floating operations still fault instead of approximating
    // a general-purpose FP11 or depending on host floating point support.
    var fps: UInt16 = 0
    var ac = InlineArray<6, Int32>(repeating: 0)
    var frac = InlineArray<6, Int32>(repeating: 0)

    private mutating func fp(_ w: UInt16) -> Bool {
        switch w {
        case 0o170000: cc = fps & 15; return true // CFCC
        case 0o170001: fps &= ~0o200; return true // SETF
        case 0o170002: fps &= ~0o100; return true // SETI
        case 0o170011: fps |= 0o200; return true  // SETD
        case 0o170012: fps |= 0o100; return true  // SETL
        default: break
        }
        let op = w & 0o177400, i = Int((w >> 6) & 3), j = Int(w & 63)
        var result: Int32, residue: Int32 = 0
        if op == 0o177000 || op == 0o175400 { // LDCIF, STCFI
            let long = fps & 0o100 != 0
            if long && (j < 8 || j == 0o27) { return false }
            let arg = operand(w, false, long)
            let low = Operand(address: arg.address &+ 2, kind: 1)
            if op == 0o175400 {
                let x = ac[i]
                let overflow = !long && (x < -32768 || x > 32767)
                cc = overflow ? 1 : x < 0 ? 8 : x == 0 ? 4 : 0
                fps = fps & ~15 | cc
                let bits = overflow ? 0 : x
                if long { write(low, UInt16(truncatingIfNeeded: bits)) }
                write(arg, UInt16(truncatingIfNeeded: long ? bits >> 16 : bits))
                return true
            }
            var x = Int32(Int16(bitPattern: read(arg)))
            if long { x = x << 16 | Int32(read(low)) } // high word first
            result = x
        } else if op == 0o171400 && j == 0o27 { // MODF #1 splits a quotient
            if fetch() != 0o40200 || i & 1 != 0 { return false }
            ac[i + 1] = ac[i]
            frac[i + 1] = 0
            result = 0
            residue = frac[i]
        } else {
            guard j < 6 else { return false }
            if op == 0o174000 { ac[j] = ac[i]; frac[j] = frac[i]; return true } // STF
            if op != 0o172400 && (frac[i] != 0 || frac[j] != 0) { return false }
            switch op {
            case 0o172400: result = ac[j]; residue = frac[j] // LDF
            case 0o172000: result = ac[i] &+ ac[j] // ADDF
            case 0o173000: result = ac[i] &- ac[j] // SUBF
            case 0o171000, 0o174400: // MULF or DIVF with integral arguments
                let a = ac[i], b = ac[j]
                if op == 0o171000 {
                    result = a &* b
                } else {
                    guard b != 0 && !(a == Int32.min && b == -1) else { return false }
                    // Compute the fractional part with 32-bit operations only.
                    var rem = (a % b).magnitude, fraction: UInt32 = 0
                    for _ in 0..<31 {
                        rem <<= 1
                        fraction <<= 1
                        if rem >= b.magnitude { rem &-= b.magnitude; fraction |= 1 }
                    }
                    result = a / b
                    residue = a ^ b < 0 ? -Int32(fraction) : Int32(fraction)
                }
            default: return false
            }
        }
        ac[i] = result
        frac[i] = residue
        fps = fps & ~15 | (result < 0 || residue < 0 ? 8 : result == 0 && residue == 0 ? 4 : 0)
        return true
    }

    mutating func step(_ w: UInt16) -> UInt32 {
        let illegal = 0x20000 | UInt32(w)
        switch w {
        case 0o000100...0o000177, 0o004000...0o004777: // JMP, JSR
            let dst = operand(w)
            if dst.kind == 4 { return illegal }
            if w >= 0o004000 {
                let link = Int((w >> 6) & 7)
                push(r[link])
                r[link] = r[7]
            }
            r[7] = dst.address
        case 0o000200...0o000207: // RTS
            let link = Int(w & 7)
            r[7] = r[link]
            let value = pop()
            r[link] = value
        case 0o000240...0o000257: cc &= ~(w & 15) // clear CC
        case 0o000260...0o000277: cc |= w & 15 // set CC
        case 0o000300...0o000377: // SWAB
            let arg = operand(w)
            let value = read(arg).byteSwapped
            write(arg, value)
            cc = nz(value, 255)
        case 0o000400...0o003777, 0o100000...0o103777: branch(w)
        case 0o005000...0o006377, 0o105000...0o106377: unary(w)
        case 0o006400...0o006477: // MARK
            r[6] = r[7] &+ 2 * (w & 63)
            r[7] = r[5]
            let value = pop()
            r[5] = value
        case 0o006700...0o006777: // SXT
            let dst = operand(w)
            let value: UInt16 = cc & 8 != 0 ? 65535 : 0
            write(dst, value)
            cc = nz(value) | (cc & 1)
        case 0o010000...0o067777, 0o110000...0o167777: binary(w)
        case 0o070000...0o077777:
            if !extended(w) { return illegal }
        case 0o104400...0o104777: return 0x10000 | UInt32(w & 255)
        case 0o170000...0o177777:
            if !fp(w) { return illegal }
        default: return illegal
        }
        return 0
    }

    mutating func run(_ budget: UInt32) -> UInt32 {
        for _ in 0..<budget {
            let instruction = fetch()
            if pdp_faulted() != 0 { return 0x30000 }
            let result = step(instruction)
            if pdp_faulted() != 0 { return 0x30000 }
            if result != 0 { return result }
        }
        return 0
    }
}

// The kernel passes a private integer and FP11 register file for the active guest.
@_cdecl("pdp_run")
func pdpRun(_ regs: UnsafeMutablePointer<UInt16>, _ budget: UInt32) -> UInt32 {
    var cpu = PDP11()
    for i in 0..<8 { unsafe cpu.r[i] = regs[i] }
    unsafe cpu.cc = regs[8] & 15
    unsafe cpu.fps = regs[9]
    for i in 0..<6 {
        let j = 10 + i*4
        unsafe cpu.ac[i] = Int32(regs[j]) << 16 | Int32(regs[j+1])
        unsafe cpu.frac[i] = Int32(regs[j+2]) << 16 | Int32(regs[j+3])
    }
    let result = cpu.run(budget)
    unsafe regs[9] = cpu.fps
    for i in 0..<6 {
        let j = 10 + i*4
        unsafe regs[j] = UInt16(truncatingIfNeeded: cpu.ac[i] >> 16)
        unsafe regs[j+1] = UInt16(truncatingIfNeeded: cpu.ac[i])
        unsafe regs[j+2] = UInt16(truncatingIfNeeded: cpu.frac[i] >> 16)
        unsafe regs[j+3] = UInt16(truncatingIfNeeded: cpu.frac[i])
    }
    for i in 0..<8 { unsafe regs[i] = cpu.r[i] }
    unsafe regs[8] = cpu.cc
    return result
}
