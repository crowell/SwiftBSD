// A FreeBSD pipe is bidirectional. Each endpoint owns its incoming queue,
// the partner is always index ^ 1. A pair can only be reused once both
// endpoints have lost their last reference (including inherited references).
enum Pipes {
    private struct Endpoint {
        var references = 0
        var bytes = InlineArray<16384, UInt8>(repeating: 0)
        var head = 0
        var used = 0
    }

    private typealias Table = InlineArray<8, Endpoint>
    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var table = Table(repeating: Endpoint())
    #else
    private static var table = Table(repeating: Endpoint())
    #endif

    // All pipe operations run to completion in the single-CPU kernel.
    // No interrupt handler accesses this table. Never suspend inside access.
    private static func access<T>(_ body: (inout Table) -> T) -> T {
        #if hasFeature(Embedded)
        unsafe body(&table)
        #else
        body(&table)
        #endif
    }

    static func allocate() -> (Int, Int)? {
        access { entries in
            for i in 0..<entries.count where i & 1 == 0 {
                if entries[i].references != 0 || entries[i + 1].references != 0 { continue }
                for j in i...(i + 1) {
                    entries[j].references = 1
                    entries[j].used = 0
                    entries[j].head = 0
                }
                return (i, i + 1)
            }
            return nil
        }
    }

    static func retain(_ index: Int) {
        access { entries in
            precondition(entries[index].references > 0)
            entries[index].references += 1
        }
    }

    static func release(_ index: Int) {
        access { entries in
            precondition(entries[index].references > 0)
            entries[index].references -= 1
        }
    }

    static func count(_ index: Int) -> UInt64 {
        access { UInt64($0[index].used) }
    }

    static func read(_ index: Int, _ address: UInt64, _ count: UInt64) -> ResultCode {
        if count == 0 { return .value(0) }
        guard count <= Int.max else { return .error(22) }
        return access { entries in
            let n = min(Int(count), entries[index].used)
            if n == 0 { return entries[index ^ 1].references == 0 ? .value(0) : .error(35) }
            let capacity = entries[index].bytes.count
            let head = entries[index].head
            guard UserSpace.write(address, UInt64(n), { output in
                for i in 0..<n { output[i] = entries[index].bytes[(head + i) % capacity] }
            }) else { return .error(14) }
            entries[index].head = (head + n) % capacity
            entries[index].used -= n
            return .value(UInt64(n))
        }
    }

    static func write(_ index: Int, _ address: UInt64, _ count: UInt64) -> ResultCode {
        if count == 0 { return .value(0) }
        guard count <= Int.max else { return .error(22) }
        let peer = index ^ 1
        return access { entries in
            guard entries[peer].references > 0 else { return .error(32) } // EPIPE
            let capacity = entries[peer].bytes.count
            let n = min(Int(count), capacity - entries[peer].used)
            // A write of at most PIPE_BUF must either fit entirely or wait.
            if n == 0 || (count <= 512 && n < count) { return .error(35) }
            let start = entries[peer].head + entries[peer].used
            return UserSpace.read(address, UInt64(n)) { input in
                for i in 0..<n { entries[peer].bytes[(start + i) % capacity] = input[i] }
                entries[peer].used += n
                return ResultCode.value(UInt64(n))
            } ?? .error(14)
        }
    }
}
