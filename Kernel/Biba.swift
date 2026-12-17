#if MAC_BIBA
// FreeBSD 15.2 sys/security/mac_biba/mac_biba.c. The opt-in profile
// labels credentials and vnodes. It does not enable MAC/Biba by default:
// policies allocating vnode labels must be present from boot.
enum Biba {
    private static func text(_ string: String, _ put: (UInt8) -> Void) {
        let bytes = string.utf8Span.span
        for byte in bytes { put(byte) }
    }

    struct Level {
        enum Kind { case low, grade, high, equal }
        let kind: Kind
        private var grade: UInt16 = 0
        private var compartments = InlineArray<4, UInt64>(repeating: 0)

        private init(_ kind: Kind) { self.kind = kind }
        static let low = Level(.low)
        static let high = Level(.high)
        static let equal = Level(.equal)

        // The two distinguished bounds lie outside the numeric range.
        // EQUAL is a wildcard in either operand, even in a range.
        func dominates(_ other: Level) -> Bool {
            if kind == .high || kind == .equal || other.kind == .equal || other.kind == .low { return true }
            guard kind == .grade, other.kind == .grade, grade >= other.grade else { return false }
            for i in 0..<4 where other.compartments[i] & ~compartments[i] != 0 { return false }
            return true
        }

        private static func number(_ bytes: Span<UInt8>) -> UInt16? {
            var value = 0
            var i = 0
            while i < bytes.count && (bytes[i] == 32 || (9...13).contains(bytes[i])) { i += 1 }
            if i < bytes.count && bytes[i] == 43 { i += 1 }
            guard i < bytes.count else { return nil }
            while i < bytes.count {
                guard (48...57).contains(bytes[i]) else { return nil }
                value = value * 10 + Int(bytes[i] - 48)
                guard value <= 65535 else { return nil }
                i += 1
            }
            return UInt16(value)
        }

        static func parse(_ bytes: Span<UInt8>) -> Level? {
            if bytes.equals("high") || bytes.equals("hi") { return .high }
            if bytes.equals("low") || bytes.equals("lo") { return .low }
            if bytes.equals("equal") || bytes.equals("eq") { return .equal }
            var level = Level(.grade)
            var split = 0
            while split < bytes.count && bytes[split] != 58 { split += 1 }
            guard let grade = number(bytes.extracting(0..<split)) else { return nil }
            level.grade = grade
            var start = split + 1
            if start >= bytes.count { return level }
            for i in start...bytes.count where i == bytes.count || bytes[i] == 43 {
                guard let part = number(bytes.extracting(start..<i)), (1...256).contains(part) else { return nil }
                let bit = Int(part) - 1
                level.compartments[bit / 64] |= 1 << (bit % 64)
                start = i + 1
            }
            return level
        }

        func emit(_ put: (UInt8) -> Void) {
            func number(_ value: Int) {
                var scale = 1
                while value / scale >= 10 { scale *= 10 }
                while scale > 0 {
                    put(48 + UInt8((value / scale) % 10))
                    scale /= 10
                }
            }
            switch kind {
            case .low: Biba.text("low", put)
            case .high: Biba.text("high", put)
            case .equal: Biba.text("equal", put)
            case .grade:
                number(Int(grade))
                var delimiter: UInt8 = 58
                for i in 0..<4 {
                    var bits = compartments[i]
                    while bits != 0 {
                        put(delimiter)
                        number(64 * i + bits.trailingZeroBitCount + 1)
                        delimiter = 43
                        bits &= bits - 1
                    }
                }
            }
        }
    }

    struct Bounds {
        var low = Level.low, high = Level.high
        func includes(_ value: Level) -> Bool { high.dominates(value) && value.dominates(low) }
    }

    // A credential always has both fields, while a requested relabel
    // may supply just one. A vnode has only an effective level.
    struct Subject {
        var effective = Level.high
        var bounds = Bounds()
        private var privileged: Bool {
            effective.kind == .equal || bounds.low.kind == .equal || bounds.high.kind == .equal ||
                (bounds.low.kind == .low && bounds.high.kind == .high)
        }

        mutating func relabel(_ change: Change) -> ResultCode {
            if let level = change.level, let range = change.range, !range.includes(level) { return .error(22) }
            if let level = change.level, !bounds.includes(level) { return .error(1) }
            if let range = change.range,
               !bounds.high.dominates(range.high) || !range.low.dominates(bounds.low) { return .error(1) }
            if !privileged && (change.level?.kind == .equal || change.range?.low.kind == .equal ||
                               change.range?.high.kind == .equal) { return .error(1) }
            if let level = change.level { effective = level }
            if let range = change.range { bounds = range }
            return .value(0)
        }

        func relabelError(_ old: Level, _ update: Level) -> UInt64? {
            guard bounds.includes(old) && bounds.includes(update) else { return 1 }
            return update.kind == .equal && !privileged ? 1 : nil
        }

        func signalError(_ target: Subject) -> UInt64? {
            if !target.effective.dominates(effective) { return 3 }
            return effective.dominates(target.effective) ? nil : 13
        }
    }

    struct Change {
        var level: Level?
        var range: Bounds?

        static func parse(_ bytes: Span<UInt8>) -> Change? {
            var change = Change()
            var start = 0
            for end in 0...bytes.count where end == bytes.count || bytes[end] == 44 {
                guard end - start >= 5, bytes.extracting(start..<(start + 5)).equals("biba/") else { return nil }
                var i = start + 5
                let first = i
                while i < end && bytes[i] != 40 { i += 1 }
                if i > first {
                    guard let level = Level.parse(bytes.extracting(first..<i)) else { return nil }
                    change.level = level
                }
                if i < end {
                    let lower = i + 1
                    while i < end && bytes[i] != 45 { i += 1 }
                    guard i + 1 < end, bytes[end - 1] == 41,
                          let low = Level.parse(bytes.extracting(lower..<i)),
                          let high = Level.parse(bytes.extracting((i + 1)..<(end - 1))),
                          high.dominates(low) else { return nil }
                    change.range = Bounds(low: low, high: high)
                }
                start = end + 1
            }
            return change
        }
    }

    // Measure before touching user memory. Even a repeated request for
    // a long compartment list must leave the input intact on overflow.
    static func output(_ input: MACLabel.Request, _ level: Level, _ range: Bounds? = nil) -> ResultCode {
        guard input.copies >= 0 else { return .error(22) }
        func emit(_ put: (UInt8) -> Void) {
            Biba.text("biba/", put)
            level.emit(put)
            if let range {
                put(40)
                range.low.emit(put)
                put(45)
                range.high.emit(put)
                put(41)
            }
        }
        var size = 0
        emit { _ in size += 1 }
        let total = max(1, (size + 1) * input.copies)
        guard total <= input.size else { return .error(22) }
        return UserSpace.write(input.buffer, UInt64(total)) { output in
            var cursor = 0
            for i in 0..<input.copies {
                if i != 0 { output[cursor] = 44; cursor += 1 }
                emit { byte in output[cursor] = byte; cursor += 1 }
            }
            output[cursor] = 0
        } ? .value(0) : .error(14)
    }
}
#endif
