// FreeBSD 15.2 kern_membarrier.c. Process-scoped registrations are shared
// by peers. A new Task starts unregistered and a successful exec resets it.
struct MemoryBarrier {
    private var registered: UInt32 = 0

    mutating func call(_ r: UserFrame) -> ResultCode {
        guard UInt32(truncatingIfNeeded: r.x1) == 0 else { return .error(22) }
        let command = UInt32(truncatingIfNeeded: r.x0)
        switch command {
        case 0: return .value(0x27f) // QUERY, no restartable sequences
        case 512: return .value(UInt64(registered))
        case 4, 16, 64:
            registered |= command
            return .value(0)
        case 1, 2, 8, 32:
            guard command == 1 || registered & (command << 1) != 0 else { return .error(1) }
            // All user threads execute here on CPU 0. An SMP scheduler
            // must also rendezvous with other CPUs running these mappings.
            if command == 32 { sync_code() } else { memory_fence() }
            return .value(0)
        default: return .error(22)
        }
    }
}
