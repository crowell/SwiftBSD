// FreeBSD 15.2 sys/kern/sysv_sem.c, single IPC namespace. All operations
// run under the shared filesystem borrow. No user pointers survive a wait.
struct SysVSemaphores {
    private struct Set {
        var key: Int32
        var sequence: UInt64
        var start: Int
        let size: Int
        let creator: UInt64, creatorGroup: UInt64
        var owner: UInt64, group: UInt64, mode: UInt64
        var changed: UInt64
        var operated: UInt64 = 0

        func id(_ index: Int) -> UInt64 { (sequence & 0x7fff) << 16 | UInt64(index) }

        func permits(_ requested: UInt64, uid: UInt64, groups: borrowing GroupSet) -> Bool {
            // IPC_M belongs to the creator and owner, independent of mode.
            let own = creator == uid || owner == uid
            if requested == 0o10000 { return own || uid == 0 }
            let bits: UInt64
            if uid == 0 { bits = 0o600 }
            else if own { bits = mode }
            else if groups.contains(group) { bits = mode << 3 }
            else if groups.contains(creatorGroup) { bits = mode << 3 }
            else { bits = mode << 6 }
            return bits & 0o600 & requested == requested
        }

        func store(_ address: UInt64, old: Bool) -> Bool {
            UserSpace.write(address, old ? 104 : 64) { bytes in
                bytes.update(repeating: 0) // includes the reserved __sem_base pointer
                let width = old ? 2 : 4
                bytes.put(0, creator, width: width)
                bytes.put(width, creatorGroup, width: width)
                bytes.put(2 * width, owner, width: width)
                bytes.put(3 * width, group, width: width)
                bytes.put(4 * width, mode | 0o1000, width: 2) // SEM_ALLOC
                bytes.put(4 * width + 2, sequence & 0x7fff, width: 2)
                bytes.put(old ? 16 : 24, UInt64(bitPattern: Int64(key)))
                bytes.put(old ? 32 : 40, UInt64(size), width: 2)
                bytes.put(old ? 40 : 48, operated)
                bytes.put(56, changed)
            }
        }
    }

    private struct Cell {
        var value: UInt16 = 0
        var pid: UInt32 = 0
    }
    private struct Op {
        var number: UInt16 = 0
        var change: Int16 = 0
        var flags: UInt16 = 0
    }
    private struct Request {
        let tid: UInt64, pid: UInt64
        let index: Int, sequence: UInt64
        var ops = SemaphoreOps<Op>(repeating: Op())
        var count = 0
        var blocked = 0
    }
    private struct Adjustment {
        let index: UInt16, number: UInt16
        var delta: Int16
    }
    private struct Undo {
        var entries = SemaphoreUndo<Adjustment?>(repeating: nil)

        mutating func adjust(_ index: Int, _ op: Op) -> UInt64? {
            var target: Int?
            for i in 0..<entries.count {
                if let entry = entries[i] {
                    if entry.index == index && entry.number == op.number { target = i; break }
                } else if target == nil { target = i }
            }
            let prior = target.map { Int(entries[$0]?.delta ?? 0) } ?? 0
            let delta = prior - Int(op.change)
            guard (-SemaphoreCapacity.adjustment...SemaphoreCapacity.adjustment).contains(delta) else { return 34 } // SEMAEM
            guard let i = target else { return 22 }
            entries[i] = delta == 0 ? nil : Adjustment(index: UInt16(index), number: op.number, delta: Int16(delta))
            return nil
        }
    }

    // SEMMNI, SEMMNS, SEMUME, SEMOPM. At most one pending semop per thread.
    private var sets = SemaphoreSets<Set?>(repeating: nil)
    private var serial = SemaphoreSets<UInt64>(repeating: 0)
    private var cells = SemaphoreCells<Cell>(repeating: Cell())
    private var used = 0
    private var undo = ProcessSlots<Undo>(repeating: Undo())
    private var pending = ThreadWaitSlots<Request?>(repeating: nil)
    private(set) var revision: UInt64 = 0
    private static var seconds: UInt64 { FileTime.now?.seconds ?? 0 }

    private static func word(_ data: Span<UInt8>, _ at: Int, _ width: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<width { value |= UInt64(data[at + i]) << (8 * i) }
        return value
    }

    private mutating func get(_ r: UserFrame, uid: UInt64, groups: borrowing GroupSet) -> ResultCode {
        let key = Int32(truncatingIfNeeded: r.x0), n = Int(Int32(truncatingIfNeeded: r.x1))
        let flags = r.x2
        var free: Int?
        for i in 0..<sets.count {
            guard let set = sets[i] else { if free == nil { free = i }; continue }
            if key == 0 || key != set.key { continue }
            if flags & 0o3000 == 0o3000 { return .error(17) }
            guard set.permits(flags & 0o700, uid: uid, groups: groups) else { return .error(13) }
            return n > set.size ? .error(22) : .value(set.id(i))
        }
        guard key == 0 || flags & 0o1000 != 0 else { return .error(2) }
        guard n > 0 && n <= cells.count else { return .error(22) }
        guard let i = free, n <= cells.count - used else { return .error(28) }
        serial[i] &+= 1
        let set = Set(key: key, sequence: serial[i], start: used, size: n, creator: uid,
                      creatorGroup: groups.effective, owner: uid, group: groups.effective,
                      mode: flags & 0o777, changed: Self.seconds)
        sets[i] = set
        for j in used..<(used + n) { cells[j] = Cell() }
        used += n
        return .value(set.id(i))
    }

    private mutating func clearUndo(_ index: Int, number: Int? = nil) {
        for p in 0..<undo.count {
            for j in 0..<undo[p].entries.count {
                guard let entry = undo[p].entries[j], entry.index == index else { continue }
                if number == nil || number == Int(entry.number) { undo[p].entries[j] = nil }
            }
        }
    }

    private mutating func control(_ r: UserFrame, uid: UInt64, groups: borrowing GroupSet) -> ResultCode {
        let old = r.x8 == 220, cmd = UInt32(truncatingIfNeeded: r.x2)
        let id = r.x0 & 0xffff_ffff, number = Int(Int32(truncatingIfNeeded: r.x1))
        let i = Int(cmd == 10 ? id : id & 0xffff)
        var arg: UInt64 = 0
        var attributes: (UInt64, UInt64, UInt64)?
        switch cmd {
        case 1, 2, 6, 8, 9, 10:
            guard let value = UserSpace.read(r.x3, 8, { Self.word($0, 0, 8) }) else { return .error(14) }
            arg = value
            if cmd == 1 {
                let width = old ? 2 : 4
                attributes = UserSpace.read(arg, old ? 104 : 64) { b in
                    (Self.word(b, 2 * width, width), Self.word(b, 3 * width, width), Self.word(b, 4 * width, 2))
                }
                if attributes == nil { return .error(14) }
            }
        default: break
        }
        guard i < sets.count, let set = sets[i], cmd == 10 || id == set.id(i), cmd <= 10 else { return .error(22) }
        let right: UInt64 = cmd < 2 ? 0o10000 : cmd == 8 || cmd == 9 ? 0o200 : 0o400
        let permitted = set.permits(right, uid: uid, groups: groups)
        if !permitted {
            // SETALL copies its input array before checking access.
            if cmd == 9, UserSpace.read(arg, UInt64(2 * set.size), { _ in true }) == nil { return .error(14) }
            return .error(13)
        }
        switch cmd {
        case 0: // IPC_RMID. Positions move, but undo records and sleepers use set IDs.
            clearUndo(i)
            used -= set.size
            for j in set.start..<used { cells[j] = cells[j + set.size] }
            sets[i] = nil
            for j in 0..<sets.count where (sets[j]?.start ?? 0) > set.start { sets[j]?.start -= set.size }
            revision &+= 1
        case 1:
            guard let attributes else { return .error(14) }
            sets[i]?.owner = attributes.0
            sets[i]?.group = attributes.1
            sets[i]?.mode = attributes.2 & 0o777
            sets[i]?.changed = Self.seconds
        case 2, 10: // IPC_STAT, SEM_STAT
            return set.store(arg, old: old) ? .value(cmd == 10 ? set.id(i) : 0) : .error(14)
        case 6:
            return UserSpace.write(arg, UInt64(2 * set.size)) { bytes in
                for j in 0..<set.size { bytes.put(2 * j, UInt64(cells[set.start + j].value), width: 2) }
            } ? .value(0) : .error(14)
        case 9:
            guard let valid = UserSpace.read(arg, UInt64(2 * set.size), { bytes in
                // FreeBSD retains the valid prefix if a later entry is out of range.
                for j in 0..<set.size {
                    let v = Self.word(bytes, 2 * j, 2)
                    guard v <= SemaphoreCapacity.maximum else { return false }
                    cells[set.start + j].value = UInt16(v)
                }
                return true
            }) else { return .error(14) }
            clearUndo(i)
            revision &+= 1
            if !valid { return .error(34) }
        default:
            guard number >= 0 && number < set.size else { return .error(22) }
            let offset = set.start + number
            switch cmd {
            case 3, 7: // GETNCNT, GETZCNT
                var count: UInt64 = 0
                for j in 0..<pending.count {
                    guard let wait = pending[j], wait.index == i, wait.sequence == set.sequence else { continue }
                    let op = wait.ops[wait.blocked]
                    if op.number == number && (op.change == 0) == (cmd == 7) { count += 1 }
                }
                return .value(count)
            case 4: return .value(UInt64(cells[offset].pid))
            case 5: return .value(UInt64(cells[offset].value))
            case 8:
                let value = arg & 0xffff_ffff
                guard value <= SemaphoreCapacity.maximum else { return .error(34) }
                cells[offset].value = UInt16(value)
                clearUndo(i, number: number)
                revision &+= 1
            default: return .error(22)
            }
        }
        return .value(0)
    }

    // Stage both the values and the process's undo ledger. No operation,
    // PID update or undo becomes visible until the whole vector succeeds.
    private mutating func apply(_ request: Request) -> ResultCode? {
        let index = request.index
        guard let set = sets[index], set.sequence == request.sequence else { return .error(82) } // EIDRM
        var staged = cells
        for j in 0..<request.count {
            let op = request.ops[j]
            let offset = set.start + Int(op.number)
            let next = Int(staged[offset].value) + Int(op.change)
            if next < 0 || (op.change == 0 && next != 0) {
                if op.flags & 0o4000 != 0 { return .error(35) }
                for k in 0..<pending.count where pending[k] == nil {
                    pending[k] = request
                    pending[k]?.blocked = j
                    return nil
                }
                return .error(28)
            }
            if op.change > 0 && next > SemaphoreCapacity.maximum { return .error(34) }
            staged[offset].value = UInt16(next)
            staged[offset].pid = UInt32(request.pid)
        }
        let p = Int(request.pid - 1)
        var adjustments = undo[p]
        var changed = false
        for j in 0..<request.count {
            let op = request.ops[j]
            guard op.change != 0 else { continue }
            changed = true
            if op.flags & 0o10000 != 0, let error = adjustments.adjust(index, op) { return .error(error) }
        }
        undo[p] = adjustments
        cells = staged
        sets[index]?.operated = Self.seconds
        if changed { revision &+= 1 }
        return .value(0)
    }

    mutating func call(_ frame: UserFrame, pid: UInt64, tid: UInt64, uid: UInt64,
                       groups: borrowing GroupSet, retry: Bool) -> ResultCode? {
        guard pid > 0 && pid <= undo.count else { return .error(22) }
        var r = frame
        // GENERIC amd64 includes COMPAT_FREEBSD7, arm64 does not.
        #if arch(x86_64)
        if r.x8 == 169 {
            let kind = UInt32(truncatingIfNeeded: r.x0)
            guard kind <= 2 else { return .error(22) }
            r.x8 = 220 + UInt64(kind)
            r.x0 = frame.x1; r.x1 = frame.x2; r.x2 = frame.x3; r.x3 = frame.x4
        }
        #else
        if r.x8 == 169 || r.x8 == 220 { return .error(78) }
        #endif
        if r.x8 == 221 { return get(r, uid: uid, groups: groups) }
        if r.x8 == 220 || r.x8 == 510 { return control(r, uid: uid, groups: groups) }
        guard r.x8 == 222 else { return .error(78) }
        if retry {
            for j in 0..<pending.count {
                guard let request = pending[j], request.tid == tid, request.pid == pid else { continue }
                pending[j] = nil
                return apply(request)
            }
            return .error(4)
        }
        let index = Int(r.x0 & 0xffff)
        guard index < sets.count else { return .error(22) }
        guard r.x2 <= SemaphoreCapacity.operations else { return .error(7) }
        var request = Request(tid: tid, pid: pid, index: index, sequence: serial[index])
        request.count = Int(r.x2)
        if r.x2 > 0 {
            guard UserSpace.read(r.x1, 6 * r.x2, { bytes in
                for j in 0..<request.count {
                    let at = 6 * j
                    request.ops[j] = Op(number: UInt16(Self.word(bytes, at, 2)),
                                        change: Int16(truncatingIfNeeded: Self.word(bytes, at + 2, 2)),
                                        flags: UInt16(Self.word(bytes, at + 4, 2)))
                }
                return true
            }) == true else { return .error(14) }
        }
        guard let set = sets[index], set.id(index) == r.x0 & 0xffff_ffff else { return .error(22) }
        var rights: UInt64 = 0
        for j in 0..<request.count {
            guard request.ops[j].number < set.size else { return .error(27) }
            rights |= request.ops[j].change == 0 ? 0o400 : 0o200
        }
        guard set.permits(rights, uid: uid, groups: groups) else { return .error(13) }
        return apply(request)
    }

    mutating func cancel(_ tid: UInt64) {
        for i in 0..<pending.count where pending[i]?.tid == tid { pending[i] = nil }
    }

    mutating func exit(_ pid: UInt64) {
        guard pid > 0 && pid <= undo.count else { return }
        for i in 0..<pending.count where pending[i]?.pid == pid { pending[i] = nil }
        let p = Int(pid - 1)
        for j in 0..<undo[p].entries.count {
            guard let adjustment = undo[p].entries[j], let set = sets[Int(adjustment.index)] else { continue }
            let offset = set.start + Int(adjustment.number)
            let value = Int(cells[offset].value) + Int(adjustment.delta)
            // semexit clamps negative values to zero, then assigns a native
            // unsigned short (positive adjustments may exceed SEMVMX).
            cells[offset].value = UInt16(truncatingIfNeeded: max(0, value))
            revision &+= 1
        }
        undo[p] = Undo()
    }
}
