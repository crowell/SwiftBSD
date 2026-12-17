// FreeBSD 15.2 MAC framework. The default GENERIC profile has no
// labeling policies. The opt-in MAC_BIBA profile claims biba elements.
enum MACLabel {
    enum Input {
        case invalid(UInt64)
        case request(Request)
    }

    struct Request {
        let buffer: UInt64
        let size: Int
        // -1 means a mandatory element had no matching policy. Keep
        // this distinct from a copy error for fd and pid precedence.
        var copies = 0
        #if MAC_BIBA
        var change: Biba.Change?
        #endif
    }

    // sys/mac.h struct mac. The copyinstr limit includes the terminating
    // NUL. A short string can fit even when its declared buffer would
    // straddle a page. Copy only the parsed, owned values across calls.
    static func copyIn(_ address: UInt64, setting: Bool = false) -> Input {
        guard let (length, buffer) = UserSpace.read(address, 16, { bytes in
            var size: UInt64 = 0, pointer: UInt64 = 0
            for i in 0..<8 {
                size |= UInt64(bytes[i]) << (8 * i)
                pointer |= UInt64(bytes[i + 8]) << (8 * i)
            }
            return (size, pointer)
        }) else { return .invalid(14) }
        guard length > 1, length <= 8192 else { return .invalid(22) }
        return UserSpace.string(buffer, limit: length, tooLong: Input.invalid(63)) { text in
            var input = Request(buffer: buffer, size: Int(length))
            #if MAC_BIBA
            if setting {
                input.change = Biba.Change.parse(text)
                return .request(input)
            }
            #endif
            var start = 0
            for i in 0...text.count where i == text.count || text[i] == 44 {
                let optional = i > start && text[start] == 63
                #if MAC_BIBA
                if text.extracting((start + (optional ? 1 : 0))..<i).equals("biba") {
                    input.copies += 1
                } else if !optional { input.copies = -1; break }
                #else
                if !optional { input.copies = -1; break }
                #endif
                start = i + 1
            }
            return .request(input)
        } ?? .invalid(14)
    }

    // Base and MAC/Biba provide no mpo_syscall hook. The framework
    // copies the policy name even when no policy handles opaque calls.
    static func invoke(_ r: UserFrame) -> ResultCode {
        UserSpace.string(r.x0, limit: 32, tooLong: ResultCode.error(63)) {
            _ in ResultCode.error(78)
        } ?? .error(14)
    }

    #if !MAC_BIBA
    static func call(_ r: UserFrame, descriptor: (UInt64) -> Bool,
                     visible: (UInt64) -> Bool) -> ResultCode {
        switch r.x8 {
        case 387, 389, 410, 411:
            // The default profile checks MPC_OBJECT_VNODE before
            // touching either pointer, even for a missing path.
            return .error(22)
        case 394: return invoke(r)
        case 384, 386, 388, 409: break
        default: return .error(78)
        }
        switch copyIn(r.x8 == 384 ? r.x0 : r.x1) {
        case .invalid(let error): return .error(error)
        case .request(let input):
            let target = r.x0 & 0xffff_ffff
            if r.x8 == 386 || r.x8 == 388 {
                return .error(descriptor(target) ? 22 : 9)
            }
            if r.x8 == 409 && !visible(target) { return .error(3) }
            guard input.copies == 0 else { return .error(22) }
            return UserSpace.write(input.buffer, 1) { $0[0] = 0 } ? .value(0) : .error(14)
        }
    }
    #endif
}
