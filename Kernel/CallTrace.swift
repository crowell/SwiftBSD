#if ABI_OBSERVE
// Private to the diagnostic scheduler. 640 bits per set, no argument data
// and no per-call serial traffic. Only the shutdown request prints a report.
struct CallTrace {
    private struct Mask {
        var words = InlineArray<10, UInt64>(repeating: 0)

        mutating func insert(_ n: UInt64) {
            if n < 640 { words[Int(n >> 6)] |= UInt64(1) << (n & 63) }
        }

        func report(_ label: StaticString) {
            Console.write("[abi-mask ")
            Console.write(label)
            for i in 0..<words.count {
                Console.write(" ")
                Console.hex(words[i])
            }
            Console.write("]\n")
        }
    }

    private var entered = Mask()
    private var returned = Mask()
    private var errors = Mask()
    private var unsupported = Mask()

    // Record the actual trap before argument shifting. Completion belongs
    // to the dispatched operation, not a second independent result.
    mutating func indirect(_ number: UInt64) {
        entered.insert(number)
    }

    mutating func enter(_ r: UserFrame, root: Bool) {
        entered.insert(r.x8)
        if r.x8 == 55 && root && r.x0 & 0x4008 != 0 {
            entered.report("entered")
            returned.report("value")
            errors.report("errno")
            unsupported.report("unsupported")
        }
    }

    mutating func complete(_ n: UInt64, _ result: ResultCode) {
        switch result {
        case .value: returned.insert(n)
        case .error(let e):
            errors.insert(n)
            if e == 78 || e == 45 { unsupported.insert(n) }
        }
    }
}
#endif
