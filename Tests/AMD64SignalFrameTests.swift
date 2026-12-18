import Synchronization

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[offset + i]) << (i * 8) }
        return value
    }
}

extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
}

// The first mapped page is read-only. Stack pages start filled with 0xa5.
enum UserSpace {
    static func addressRange(_ address: UInt64, _ length: UInt64) -> Bool {
        address < end && length <= end - address
    }
    static func executable(_ va: UInt64) -> Bool { va >= 4096 && va < 8192 }
    static let end: UInt64 = 0x1000_0000 // XFCE includes a high mmap arena
    private static let memory = Mutex([UInt8](repeating: 0xa5, count: 0x5000))

    static func accessible(_ va: UInt64, _ count: UInt64, writing: Bool = false) -> Bool {
        va >= (writing ? 0x2000 : 0x1000) && va < 0x5000 && count <= 0x5000 - va
    }

    static func read<T>(_ va: UInt64, _ count: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard accessible(va, count) else { return nil }
        let copy = memory.withLock { $0 }
        return body(copy.span.extracting(Int(va)..<Int(va + count)))
    }

    static func write(_ va: UInt64, _ count: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard accessible(va, count, writing: true) else { return false }
        memory.withLock { page in
            let range = Int(va)..<Int(va + count)
            var bytes = Array(page[range])
            var span = bytes.mutableSpan
            body(&span)
            page.replaceSubrange(range, with: bytes)
        }
        return true
    }

    static func word(_ at: UInt64) -> UInt64 { read(at, 8) { $0.littleWord(at: 0) }! }
    static func put(_ at: UInt64, _ value: UInt64) {
        precondition(write(at, 8) { $0.storeWord(value, at: 0) })
    }
}

@main
struct AMD64SignalFrameTests {
    static func deliver(_ r: inout UserFrame) -> Bool {
        SignalFrame.deliver(&r, handler: 0x1400, signal: 30, maskLo: 5, maskHi: 9, trampoline: 0x1800)
    }

    static func main() {
        var r = UserFrame()
        for invalid: UInt64 in [0, 8, 0x2000, 0x2450, .max] {
            r.sp = invalid
            precondition(!deliver(&r) && r.sp == invalid)
        }
        r.sp = 0x41a8 // frame straddles two pages
        r.pc = 0x1300
        r.pstate = 0xcd7
        r.tls = 0x3000
        r.gsBase = 0x3180
        r.x0 = 17
        r.x1 = 18
        r.x2 = 19
        r.x3 = 20
        r.x8 = 25
        r.x12 = 29
        r.x13 = 30 // RCX and R11 remain live across timer preemption
        r.x14 = 31
        r.fpcr = 1
        r.vectors.0 = 0x37f
        r.vectors.3 = 0xffbf_0000_1f80
        r.vectors.20 = 0x1234
        r.vectors.51 = 0x5678
        r.vectors.52 = .max
        precondition(deliver(&r))
        let frame = r.sp
        let uc = frame + 16
        precondition(frame == 0x3d50 && r.pc == 0x1800 && r.pstate == 0x8d7)
        precondition(r.x0 == 30 && r.x1 == frame + 896 && r.x2 == uc)
        precondition(UserSpace.word(frame) == 0x1400 && UserSpace.word(frame + 896) == 30)
        precondition(UserSpace.word(uc) == 5 && UserSpace.word(uc + 8) == 9)
        precondition(UserSpace.word(frame + 88) == 25 && UserSpace.word(frame + 112) == 20)
        precondition(UserSpace.word(uc + 48) == 30 && UserSpace.word(uc + 104) == 31)
        precondition(UserSpace.word(frame + 192) == 0x1300 && UserSpace.word(frame + 216) == 0x41a8)
        precondition(UserSpace.word(frame + 256) == 0x37f && UserSpace.word(frame + 768) == 0x3000)
        precondition(UserSpace.word(uc + 760) == 0x3180)
        precondition(UserSpace.word(frame + 672) == 0) // reserved FXSAVE bytes
        precondition(UserSpace.word(frame + 976) == 0xa5a5_a5a5_a5a5_a5a5) // padding and red zone

        // Nested delivery starts with a fresh x87/SSE state.
        precondition(r.fpcr == 0 && deliver(&r))
        let inner = r.x2
        precondition(SignalFrame.restore(&r, address: inner) != nil && r.sp == frame)
        precondition(r.fpcr == 0 && r.vectors.0 == 0 && r.x2 == uc)
        precondition(SignalFrame.restore(&r, address: uc + 8) == nil)
        precondition(SignalFrame.restore(&r, address: .max - 15) == nil)

        // Malformed frames may not alter any live register on failure.
        let invalid: [(UInt64, UInt64)] = [
            (160, 4), (176, .max), (184, 8), (192, 0x3002), (192, 0x202),
            (200, 0), (200, 0x1800), (200, .max), (208, 16), (216, 0),
            (224, 1), (232, .max), (264, 0xffff_ffff_0001_0000),
            (264, 0xffff_ffff_0000_1fc0), (752, UserSpace.end), (752, .max), (760, .max),
            (144, 1 << 32), (160, 0x0010_001b_0000_0003), (176, 0x2000),
            (768, 1), (776, 1), (784, 1)
        ]
        r.x8 = 417
        r.x13 = 0
        r.x14 = 0
        r.gsBase = 0x3220
        for (offset, value) in invalid {
            let original = UserSpace.word(uc + offset)
            UserSpace.put(uc + offset, value)
            precondition(SignalFrame.restore(&r, address: uc) == nil)
            precondition(SignalFrame.restore(&r, address: uc, signal: false) == nil)
            precondition(r.sp == frame && r.x8 == 417 && r.pc == 0x1800 && r.fpcr == 0)
            precondition(r.gsBase == 0x3220)
            UserSpace.put(uc + offset, original)
        }

        // Permit DAZ only if the CPU supplied that bit in MXCSR_MASK.
        r.vectors.3 = 0xffff_0000_1f80
        UserSpace.put(uc + 264, 0x1fc0)
        let masks = SignalFrame.restore(&r, address: uc)
        precondition(masks?.0 == 5 && masks?.1 == 9)
        precondition(r.pc == 0x1300 && r.sp == 0x41a8 && r.tls == 0x3000 && r.pstate == 0xcd7)
        precondition(r.x0 == 17 && r.x1 == 18 && r.x2 == 19 && r.x3 == 20 && r.x8 == 25 && r.x12 == 29)
        precondition(r.x13 == 30 && r.x14 == 31 && r.gsBase == 0x3180)
        precondition(r.fpcr == 1 && r.vectors.3 == 0xffff_0000_1fc0)
        precondition(r.vectors.20 == 0x1234 && r.vectors.51 == 0x5678 && r.vectors.52 == 0)

        // A worker's TCB can be above the original 128 MiB address limit.
        r.fpcr = 0
        r.tls = 0x0e00_3000
        precondition(deliver(&r))
        r.tls = 0
        precondition(SignalFrame.restore(&r, address: uc) != nil && r.tls == 0x0e00_3000)
        // An unaligned alternate stack must save the interrupted SP and
        // restore it without writing beyond the registered range.
        r.sp = 0x41a8
        precondition(SignalFrame.deliver(&r, handler: 0x1400, signal: 30,
            maskLo: 0, maskHi: 0, trampoline: 0x1800, stack: (0x2003, 4096, 0), alternateTop: 0x3003))
        let alternate = r.x2
        precondition(r.sp == 0x3000 - 976)
        precondition(UserSpace.word(alternate + 824) == 0x2003)
        precondition(UserSpace.word(alternate + 832) == 4096 && UserSpace.word(alternate + 840) == 0)
        precondition(UserSpace.word(alternate + 16) == 0) // mc_onstack
        precondition(SignalFrame.restore(&r, address: alternate) != nil && r.sp == 0x41a8)
        // A nested signal cannot spill into an adjacent writable mapping.
        r.sp = 0x2b00
        precondition(!SignalFrame.deliver(&r, handler: 0x1400, signal: 30,
            maskLo: 0, maskHi: 0, trampoline: 0x1800, stack: (0x2800, 4096, 1)))
        precondition(r.sp == 0x2b00)
        // Only the prefix before uc_link is required at the end of a page.
        let address: UInt64 = 0x5000 - 816
        r.sp = 0x3008
        r.pc = 0x1300
        r.pstate = 0x43
        r.x8 = 421
        r.x2 = 99
        r.fpcr = 1
        r.vectors.3 = 0xffbf_0000_1f80
        r.vectors.51 = 1234
        precondition(!SignalFrame.capture(&r, address: address + 16, maskLo: 0, maskHi: 0, onStack: true))
        precondition(SignalFrame.capture(&r, address: address, maskLo: 7, maskHi: 9, onStack: true))
        precondition(r.x8 == 421 && r.x2 == 99 && UserSpace.word(address + 16) == 1)
        r.vectors.51 = 0
        precondition(SignalFrame.restore(&r, address: address) == nil)
        let resumed = SignalFrame.restore(&r, address: address, signal: false)
        precondition(resumed?.0 == 7 && resumed?.1 == 9)
        precondition(r.x8 == 0 && r.x2 == 0 && r.pstate == 0x42 && r.vectors.51 == 1234)
        // A context without _MC_HASBASES must leave both bases unchanged.
        UserSpace.put(address + 160, 0x001b_001b_0000_0001)
        r.tls = 0x1234
        r.gsBase = 0x4567
        precondition(SignalFrame.restore(&r, address: address, signal: false) != nil && r.tls == 0x1234)
        precondition(r.gsBase == 0x4567)
        print("FreeBSD amd64 signal frame tests passed")
    }
}
