// Per-process FreeBSD user records. KTRFAC_INHERIT and other trace
// facilities are rejected. Fork builds a fresh Task with an empty log.
struct UserTrace {
    private var file = Filesystem.KernelLog()

    mutating func close() { file.close() }

    mutating func call(_ r: UserFrame, process: borrowing Process, tid: UInt64,
                       name: ProcessInfo.Command?) -> ResultCode {
        if r.x8 == 45 {
            let op = UInt32(truncatingIfNeeded: r.x1)
            let facilities = UInt32(truncatingIfNeeded: r.x2) & 0x7fff_ffff
            if op & 3 != 2 && facilities == 0 { return .error(22) }
            guard op <= 1, facilities == 1 << 7,
                  UInt32(truncatingIfNeeded: r.x3) == process.pid else { return .error(45) }
            if op == 1 { close(); return .value(0) }
            return file.open(r.x0, fs: process.fs, uid: process.uid, readWrite: true)
        }
        // Disabled tracing does not touch the supplied buffer.
        guard file.enabled else { return .value(0) }
        guard r.x1 <= 2048 else { return .error(22) }
        let command = process.info.name
        return emit(r, pid: process.pid, tid: tid, name: name ?? command)
    }

    private mutating func emit(_ r: UserFrame, pid: UInt64, tid: UInt64,
                               name: ProcessInfo.Command) -> ResultCode {
        // sys/ktrace.h version 1 on both LP64 targets. Write each header
        // and its bytes as one append, including unaligned payload sizes.
        let length = Int(r.x1)
        var record = InlineArray<2112, UInt8>(repeating: 0)
        var bytes = record.mutableSpan
        if length > 0 {
            guard UserSpace.read(r.x0, r.x1, { input in
                for i in 0..<length { bytes[64 + i] = input[i] }
                return true
            }) == true else { return .error(14) }
        }
        guard let now = SystemInfo.wall.at(clock_ticks()) else { close(); return .error(5) }
        bytes.put(0, UInt64(length), width: 4)
        bytes.put(4, 0x4007, width: 2)
        bytes.put(6, 1, width: 2)
        bytes.put(8, pid, width: 4)
        for i in 0..<20 { bytes[12 + i] = name[i] }
        bytes.put(32, now.seconds)
        bytes.put(40, now.nanos)
        bytes.put(48, tid)
        // CPU 0 and trailing padding stay zero. As in FreeBSD, an I/O
        // failure disables tracing without changing the submitted call.
        if !file.append(record.span.extracting(0..<(64 + length))) { close() }
        return .value(0)
    }
}
