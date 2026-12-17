import Synchronization

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var n: UInt64 = 0
        for i in 0..<8 { n |= UInt64(self[offset + i]) << (8 * i) }
        return n
    }
}
extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

// One read-only code page followed by two writable stack pages.
enum UserSpace {
    static func executable(_ va: UInt64) -> Bool { va >= 4096 && va < 8192 }
    private static let memory = Mutex([UInt8](repeating: 0xaa, count: 16384))
    static func accessible(_ va: UInt64, _ n: UInt64, writing: Bool = false) -> Bool {
        va >= (writing ? 8192 : 4096) && va < 16384 && n <= 16384 - va
    }
    static func read<T>(_ va: UInt64, _ n: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard accessible(va, n) else { return nil }
        let copy = memory.withLock { $0 }
        return body(copy.span.extracting(Int(va)..<Int(va + n)))
    }
    static func write(_ va: UInt64, _ n: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard accessible(va, n, writing: true) else { return false }
        memory.withLock { page in
            let range = Int(va)..<Int(va + n)
            var part = Array(page[range])
            var span = part.mutableSpan
            body(&span)
            page.replaceSubrange(range, with: part)
        }
        return true
    }
    static func word(_ va: UInt64) -> UInt64 { read(va, 8) { $0.littleWord(at: 0) }! }
    static func put(_ va: UInt64, _ value: UInt64) {
        precondition(write(va, 8) { $0.storeWord(value, at: 0) })
    }
}

@main
struct ARM64SignalFrameTests {
    static func main() {
        var r = UserFrame()
        r.x0 = 1; r.x1 = 2; r.x2 = 3; r.x3 = 4; r.x4 = 5
        r.x5 = 6; r.x6 = 7; r.x7 = 8; r.x8 = 9; r.x9 = 10
        r.x10 = 11; r.x11 = 12; r.x12 = 13; r.x13 = 14; r.x14 = 15
        r.x15 = 16; r.x16 = 17; r.x17 = 18; r.x18 = 19; r.x19 = 20
        r.x20 = 21; r.x21 = 22; r.x22 = 23; r.x23 = 24; r.x24 = 25
        r.x25 = 26; r.x26 = 27; r.x27 = 28; r.x28 = 29; r.x29 = 30
        r.x30 = 31
        r.vectors = (
            32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47,
            48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63,
            64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 74, 75, 76, 77, 78, 79,
            80, 81, 82, 83, 84, 85, 86, 87, 88, 89, 90, 91, 92, 93, 94, 95
        )
        r.pstate = 0xd000_0800 // interrupted BLR has a pending BTYPE check
        r.sp = 16000
        r.pc = 4400
        r.tls = 0xbadface
        r.far = 0xdeadbeef
        r.fpcr = 0x0700_0000
        r.fpsr = 0xe000_0000
        func deliver() -> Bool {
            SignalFrame.deliver(&r, handler: 4500, signal: 30, maskLo: 50, maskHi: 73, trampoline: 4700)
        }
        precondition(deliver())
        precondition(r.pstate == 0xd000_0000) // handler starts without an inherited branch
        let frame: UInt64 = 16000 - 1056
        let uc = frame + 80
        precondition(r.x0 == 30 && r.x1 == frame && r.sp == frame && r.x2 == uc && r.x8 == 4500 && r.pc == 4700)
        let get = UserSpace.word
        precondition(get(frame) == 30 && get(frame + 8) == 0 && get(frame + 16) == 0)
        precondition(get(uc) == 50 && get(uc + 8) == 73)
        for i in 0..<31 { precondition(get(uc + 16 + UInt64(i * 8)) == UInt64(i + 1)) }
        for i in 0..<64 { precondition(get(uc + 288 + UInt64(i * 8)) == UInt64(i + 32)) }
        precondition(get(uc + 264) == 16000 && get(uc + 272) == 4400 && get(uc + 280) == 0xd000_0800)
        precondition(get(uc + 800) == 0x0700_0000_e000_0000 && get(uc + 808) == 1 && get(uc + 816) == 1)
        precondition(get(uc + 824) == 15992 && get(15992) == 0x0000_0008_a5a5_a5a5)
        precondition(get(uc + 920) == 4 && get(uc + 928) == 0)
        precondition(get(16000) == 0xaaaa_aaaa_aaaa_aaaa)

        precondition(deliver())
        let nested = r.x2
        precondition(SignalFrame.restore(&r, address: nested) != nil)
        precondition(r.x2 == uc && r.pc == 4700)

        // Forged return modes, interrupt masks, pointers and extension headers
        // must fail before any register is replaced.
        let invalid: [(UInt64, UInt64)] = [
            (280, 5), (280, 0x3c0), (280, .max), (272, 4097), (272, 0x4000_0000),
            (264, 0), (264, 12345), (824, .max), (824, uc), (816, 5),
            (272, 0x2000), (800, 0x8000_0000_0000_0000), (800, 0x4000), (808, 2)
        ]
        for (offset, forged) in invalid {
            let value = get(uc + offset)
            UserSpace.put(uc + offset, forged)
            precondition(SignalFrame.restore(&r, address: uc) == nil)
            precondition(SignalFrame.restore(&r, address: uc, signal: false) == nil)
            precondition(r.x0 == 30 && r.sp == frame && r.pc == 4700)
            UserSpace.put(uc + offset, value)
        }
        precondition(SignalFrame.restore(&r, address: .max) == nil)

        r = UserFrame()
        r.tls = 0xabc
        let (lo, hi) = SignalFrame.restore(&r, address: uc)!
        precondition(lo == 50 && hi == 73)
        let registers: [UInt64] = [
            r.x0, r.x1, r.x2, r.x3, r.x4, r.x5, r.x6, r.x7, r.x8, r.x9,
            r.x10, r.x11, r.x12, r.x13, r.x14, r.x15, r.x16, r.x17, r.x18, r.x19,
            r.x20, r.x21, r.x22, r.x23, r.x24, r.x25, r.x26, r.x27, r.x28, r.x29,
            r.x30,
            r.vectors.0, r.vectors.1, r.vectors.2, r.vectors.3, r.vectors.4, r.vectors.5,
            r.vectors.6, r.vectors.7, r.vectors.8, r.vectors.9, r.vectors.10, r.vectors.11,
            r.vectors.12, r.vectors.13, r.vectors.14, r.vectors.15, r.vectors.16, r.vectors.17,
            r.vectors.18, r.vectors.19, r.vectors.20, r.vectors.21, r.vectors.22, r.vectors.23,
            r.vectors.24, r.vectors.25, r.vectors.26, r.vectors.27, r.vectors.28, r.vectors.29,
            r.vectors.30, r.vectors.31, r.vectors.32, r.vectors.33, r.vectors.34, r.vectors.35,
            r.vectors.36, r.vectors.37, r.vectors.38, r.vectors.39, r.vectors.40, r.vectors.41,
            r.vectors.42, r.vectors.43, r.vectors.44, r.vectors.45, r.vectors.46, r.vectors.47,
            r.vectors.48, r.vectors.49, r.vectors.50, r.vectors.51, r.vectors.52, r.vectors.53,
            r.vectors.54, r.vectors.55, r.vectors.56, r.vectors.57, r.vectors.58, r.vectors.59,
            r.vectors.60, r.vectors.61, r.vectors.62, r.vectors.63
        ]
        for i in registers.indices { precondition(registers[i] == UInt64(i + 1)) }
        precondition(r.pc == 4400 && r.sp == 16000 && r.pstate == 0xd000_0800 && r.tls == 0xabc && r.far == 0)
        precondition(r.fpcr == 0x0700_0000 && r.fpsr == 0xe000_0000)

        // A handler may edit the machine context before sigreturn.
        UserSpace.put(uc + 16, 4321)
        UserSpace.put(uc + 272, 4404)
        UserSpace.put(uc + 816, 0)
        r.vectors.63 = 123
        precondition(SignalFrame.restore(&r, address: uc) != nil)
        precondition(r.x0 == 4321 && r.pc == 4404 && r.vectors.63 == 123)
        for sp: UInt64 in [0, 64, 8192, 16001, UInt64.max - 15] {
            r.sp = sp
            precondition(!deliver())
        }
        // An unaligned alternate stack must save the interrupted SP and
        // restore it without writing beyond the registered range.
        r.sp = 16000
        precondition(SignalFrame.deliver(&r, handler: 4500, signal: 30,
            maskLo: 0, maskHi: 0, trampoline: 4700, stack: (0x2003, 4096, 0), alternateTop: 0x3003))
        let alternate = r.x2
        precondition(r.sp == 0x3000 - 1056)
        precondition(UserSpace.word(alternate + 904) == 0x2003)
        precondition(UserSpace.word(alternate + 912) == 4096 && UserSpace.word(alternate + 920) == 0)
        precondition(UserSpace.word(alternate + 824) == 0x2ff8) // mc_ptr on this stack
        precondition(SignalFrame.restore(&r, address: alternate) != nil && r.sp == 16000)
        // A nested signal cannot spill into an adjacent writable mapping.
        r.sp = 0x2b00
        precondition(!SignalFrame.deliver(&r, handler: 4500, signal: 30,
            maskLo: 0, maskHi: 0, trampoline: 4700, stack: (0x2800, 4096, 1)))
        precondition(r.sp == 0x2b00)
        // Only the prefix before uc_link is required at the end of a page.
        let address: UInt64 = 0x4000 - 896
        r.sp = 0x3000
        r.pc = 0x1300
        r.pstate = 0xf000_0000
        r.x0 = 99
        r.x1 = 100
        r.vectors.63 = 1234
        precondition(!SignalFrame.capture(&r, address: address + 16, maskLo: 0, maskHi: 0, onStack: false))
        precondition(SignalFrame.capture(&r, address: address, maskLo: 7, maskHi: 9, onStack: false))
        precondition(r.x0 == 99 && get(address + 824) == 0)
        r.tls = 0x1234
        r.vectors.63 = 0
        precondition(SignalFrame.restore(&r, address: address) == nil)
        let masks = SignalFrame.restore(&r, address: address, signal: false)
        precondition(masks?.0 == 7 && masks?.1 == 9)
        precondition(r.x0 == 0 && r.x1 == 100 && r.pstate == 0xd000_0000)
        precondition(r.tls == 0x1234 && r.vectors.63 == 1234)
        print("ARM64 signal frame tests passed")
    }
}
