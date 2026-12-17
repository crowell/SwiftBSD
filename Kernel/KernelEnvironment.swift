// One dynamic kenv for the entire boot, independent of each process's environ.
// Calls are serialized by the scheduler. A record is exactly name=value\0.
struct KernelEnvironment {
    private struct Entry {
        // KENV_MNAMELEN and KENV_MVALLEN are both 128, excluding terminators.
        var bytes = InlineArray<258, UInt8>(repeating: 0)
        var length = 0

        mutating func append(_ address: UInt64, limit: Int, separator: UInt8) -> UInt64 {
            UserSpace.string(address, limit: UInt64(limit), tooLong: UInt64(63)) { string in
                guard string.count < bytes.count - length else { return 63 }
                for i in 0..<string.count { bytes[length + i] = string[i] }
                bytes[length + string.count] = separator
                length += string.count + 1
                return 0
            } ?? 14
        }
    }

    private var entries = InlineArray<512, Entry>(repeating: Entry())
    private var count = 0

    private func find(_ key: borrowing Entry) -> Int? {
        records: for i in 0..<count where entries[i].length > key.length {
            for j in 0..<key.length where entries[i].bytes[j] != key.bytes[j] { continue records }
            return i
        }
        return nil
    }

    private func dump(_ address: UInt64, length: Int) -> ResultCode {
        var needed = 0
        for i in 0..<count { needed += entries[i].length }
        guard address != 0, length > 0, needed > 0 else { return .value(UInt64(needed)) }
        let size = min(length, needed)
        guard UserSpace.write(address, UInt64(size), { output in
            var offset = 0
            for i in 0..<count {
                let n = min(entries[i].length, size - offset)
                for j in 0..<n { output[offset + j] = entries[i].bytes[j] }
                offset += n
                if offset == size { break }
            }
        }) else { return .error(14) }
        // A short buffer receives a prefix and the total required size.
        return .value(size == needed ? 0 : UInt64(needed))
    }

    mutating func call(_ r: UserFrame, uid: UInt64) -> ResultCode {
        let operation = UInt32(truncatingIfNeeded: r.x0)
        let length = Int(Int32(truncatingIfNeeded: r.x3))
        switch operation {
        case 1, 2: guard uid == 0 else { return .error(1) }
        case 3: return dump(r.x2, length: length)
        case 4, 5: return .error(2) // No preserved loader or static snapshot.
        default: break
        }

        var record = Entry()
        let error = record.append(r.x1, limit: 129, separator: 61)
        guard error == 0 else { return .error(error) }
        let index = find(record)
        // FreeBSD compares GET and SET lengths as size_t, then bounds the copy.
        let limit = length < 0 ? Int.max : length
        switch operation {
        case 0: // KENV_GET
            guard let index else { return .error(2) }
            let start = record.length
            let n = min(limit, entries[index].length - start)
            if n == 0 { return .value(0) }
            guard UserSpace.write(r.x2, UInt64(n), { output in
                for j in 0..<n { output[j] = entries[index].bytes[start + j] }
            }) else { return .error(14) }
            return .value(UInt64(n))
        case 1: // KENV_SET
            guard limit > 0 else { return .error(22) }
            let error = record.append(r.x2, limit: min(limit, 129), separator: 0)
            guard error == 0 else { return .error(error) }
            let slot = index ?? count
            guard slot < entries.count else { return .error(28) }
            entries[slot] = record
            if slot == count { count += 1 }
            return .value(0)
        case 2: // KENV_UNSET
            guard let index else { return .error(2) }
            count -= 1
            for i in index..<count { entries[i] = entries[i + 1] }
            entries[count] = Entry()
            return .value(0)
        default: return .error(22)
        }
    }
}
