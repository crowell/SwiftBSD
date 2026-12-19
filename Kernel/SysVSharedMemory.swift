// FreeBSD 15.2 LP64 shmid_ds. Segment identifiers survive fork and exec,
// while each attachment belongs to one address space. IPC_RMID unlinks
// the key immediately and defers destruction until the last detach.
struct SysVSharedMemory {
    struct Mapping {
        let address: UInt64
        let index: Int
    }
    typealias Attachments = AttachmentSlots<Mapping?>

    private struct Segment {
        var key: UInt64 = 0
        var sequence: UInt64 = 0
        var size: UInt64 = 0
        var owner: UInt64 = 0, group: UInt64 = 0, mode: UInt64 = 0
        var creator: UInt64 = 0, creatorGroup: UInt64 = 0
        var pid: UInt64 = 0, last: UInt64 = 0, count: UInt64 = 0
        var attached: UInt64 = 0, detached: UInt64 = 0, changed: UInt64 = 0
        var removed = false

        func id(_ index: Int) -> UInt64 { sequence << 16 | UInt64(index) }

        func allows(_ bits: UInt64, _ credentials: borrowing Credentials) -> Bool {
            let uid = credentials.uid
            if uid == 0 { return true }
            let shift: Int
            if uid == owner || uid == creator { shift = 6 }
            else if credentials.groups.contains(group) { shift = 3 }
            else if credentials.groups.contains(creatorGroup) { shift = 3 }
            else { shift = 0 }
            return (mode >> shift) & bits == bits
        }

        func stat(_ address: UInt64, old: Bool) -> ResultCode {
            let width = old ? 2 : 4
            let t = old ? 40 : 56
            return UserSpace.write(address, old ? 72 : 80) { b in
                b.update(repeating: 0)
                b.put(0, creator, width: width)
                b.put(width, creatorGroup, width: width)
                b.put(width * 2, owner, width: width)
                b.put(width * 3, group, width: width)
                b.put(width * 4, mode | 0x800 | (removed ? 0x400 : 0), width: 2)
                b.put(width * 4 + 2, sequence, width: 2)
                b.put(old ? 16 : 24, key)
                b.put(old ? 24 : 32, size, width: old ? 4 : 8)
                b.put(old ? 28 : 40, last, width: 4)
                b.put(old ? 32 : 44, pid, width: 4)
                b.put(old ? 36 : 48, count, width: old ? 2 : 4)
                b.put(t, attached)
                b.put(t + 8, detached)
                b.put(t + 16, changed)
            } ? .value(0) : .error(14)
        }
    }

    // Keep large page vectors separate so metadata lookups stay cheap.
    private var pages = SharedMemorySlots<UserSpace.SharedPages>(repeating: UserSpace.SharedPages())
    private var segments = SharedMemorySlots<Segment>(repeating: Segment())
    private var now: UInt64 { FileTime.now?.seconds ?? 0 }

    private mutating func get(_ r: UserFrame, _ p: borrowing Process) -> ResultCode {
        let key = r.x0
        if key != 0 {
            for i in 0..<segments.count where segments[i].key == key {
                if r.x2 & 0o3000 == 0o3000 { return .error(17) }
                if r.x1 > segments[i].size { return .error(22) }
                return .value(segments[i].id(i))
            }
            guard r.x2 & 0o1000 != 0 else { return .error(2) }
        }
        guard r.x1 > 0, r.x1 <= FrameAllocator.sharedLimit else { return .error(22) }
        let size = (r.x1 + 4095) & ~4095
        for i in 0..<segments.count where segments[i].size == 0 {
            guard pages[i].allocate(size) else { return .error(12) }
            let seq = (segments[i].sequence + 1) & 0x7fff
            let gid = p.credentials.groups.effective
            segments[i] = Segment(key: key, sequence: seq, size: size,
                owner: p.uid, group: gid, mode: r.x2 & 0o777, creator: p.uid,
                creatorGroup: gid, pid: p.pid, changed: now)
            return .value(segments[i].id(i))
        }
        return .error(28)
    }

    private mutating func collect(_ i: Int) {
        if segments[i].removed && segments[i].count == 0 {
            pages[i].destroy()
            segments[i] = Segment(sequence: segments[i].sequence)
        }
    }

    private func segment(_ id: UInt64) -> Int? {
        let i = Int(id & 0xffff)
        guard i < segments.count, segments[i].size != 0,
              segments[i].id(i) == id & 0xffff_ffff else { return nil }
        return i
    }

    private mutating func control(_ r: UserFrame, _ c: borrowing Credentials) -> ResultCode {
        let old = r.x8 == 229
        let cmd = r.x1 & 0xffff_ffff
        // Both sys_shmctl and freebsd7_shmctl copy IPC_SET before calling
        // kern_shmctl, so a bad address takes precedence over a stale ID.
        var settings: (uid: UInt64, gid: UInt64, mode: UInt64)?
        if cmd == 1 {
            settings = UserSpace.read(r.x2, old ? 72 : 80) { b in
                let mask: UInt64 = old ? 0xffff : 0xffff_ffff
                return (b.littleWord(at: old ? 4 : 8) & mask, b.littleWord(at: old ? 6 : 12) & mask,
                        b.littleWord(at: old ? 8 : 16) & 0o777)
            }
            guard settings != nil else { return .error(14) }
        }
        guard let i = segment(r.x0) else { return .error(22) }
        let seg = segments[i]
        if cmd == 2 {
            guard seg.allows(4, c) else { return .error(13) }
            return seg.stat(r.x2, old: old)
        }
        guard cmd <= 1 else { return .error(22) }
        let uid = c.uid
        guard uid == 0 || uid == seg.owner || uid == seg.creator else { return .error(13) }
        if let settings {
            segments[i].owner = settings.uid
            segments[i].group = settings.gid
            segments[i].mode = settings.mode
            segments[i].changed = now
        } else {
            segments[i].key = 0
            segments[i].removed = true
            collect(i)
        }
        return .value(0)
    }

    mutating func call(_ r: UserFrame, process p: inout Process, views: inout Attachments) -> ResultCode {
        if r.x8 == 231 { return get(r, p) }
        if r.x8 == 230 {
            for j in 0..<views.count {
                guard let view = views[j], view.address == r.x0 else { continue }
                let length = segments[view.index].size
                UserSpace.detachShared(view.address, length: length)
                for _ in 0..<(length / 4096) { p.memory.unmapped(resident: true) }
                views[j] = nil
                drop(view.index)
                return .value(0)
            }
            return .error(22)
        }
        if r.x8 != 228 { return control(r, p.credentials) }
        guard let i = segment(r.x0) else { return .error(22) }
        let readOnly = r.x2 & 0o10000 != 0
        guard segments[i].allows(readOnly ? 4 : 6, p.credentials) else { return .error(13) }
        if r.x1 != 0 && r.x2 & 0o40000 != 0 { return .error(45) } // SHM_REMAP
        let hint = r.x2 & 0o20000 == 0 ? r.x1 : r.x1 & ~4095
        for j in 0..<views.count where views[j] == nil {
            let size = segments[i].size
            if p.wireFuture && !UserSpace.canWire(size, limit: p.resources.lockLimit) { return .error(12) }
            guard let address = p.anon.allocate(hint: hint, length: size, protection: readOnly ? 1 : 3,
                    flags: r.x1 == 0 ? 0x1002 : 0x5012, descriptor: .max, offset: 0)
            else { return .error(p.anon.error) }
            guard pages[i].attach(address, readOnly: readOnly) else { return .error(12) }
            views[j] = Mapping(address: address, index: i)
            segments[i].count += 1
            segments[i].last = p.pid
            segments[i].attached = now
            if p.wireFuture { UserSpace.wireMapped(address, size) }
            p.memory.mapped(size)
            return .value(address)
        }
        return .error(24)
    }

    mutating func inherit(_ views: borrowing Attachments) {
        for i in 0..<views.count {
            if let view = views[i] { segments[view.index].count += 1 }
        }
    }

    private mutating func drop(_ index: Int) {
        segments[index].count -= 1
        segments[index].detached = now
        collect(index)
    }

    // Called after the VM has already torn down the old address space.
    mutating func discard(_ views: inout Attachments) {
        for i in 0..<views.count {
            if let view = views[i] { drop(view.index); views[i] = nil }
        }
    }

    mutating func shutdown() {
        for i in 0..<pages.count { pages[i].destroy() }
    }
}
