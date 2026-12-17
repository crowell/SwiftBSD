// FreeBSD 15.2 sys/kern/uipc_sem.c. These are semid_t file descriptors,
// independent of libc sem_t and its _umtx_op protocol. Only the filesystem
// table owns this pool. A name, an open description or a sleeping waiter
// each keeps an object alive, even after descriptor reuse.
struct Ksem {
    enum Action {
        case done(ResultCode)
        case block(Int)
        case posted(Int)
    }

    private struct Object {
        var attributes: FilePermissions
        var times = FileTimes()
        var value: UInt32
        var descriptions = 1
        var waiters = 0
        var dead = false
        let anonymous: Bool
        var name = InlineArray<1023, UInt8>(repeating: 0)
        var length = 0 // zero after unlink, including for formerly named objects

        init(_ attributes: FilePermissions, _ value: UInt32, _ path: Span<UInt8>) {
            self.attributes = attributes
            self.value = value
            anonymous = path.isEmpty
            length = path.count
            for i in 0..<path.count { name[i] = path[i] }
            if let now = FileTime.now {
                times = FileTimes(access: now, modified: now, changed: now, birth: now)
            }
        }

        func matches(_ path: Span<UInt8>) -> Bool {
            guard length > 0 && path.count == length else { return false }
            for i in 0..<length where path[i] != name[i] { return false }
            return true
        }

        mutating func operate(_ r: UserFrame, index: Int, expired: Bool) -> Action {
            guard !dead else { return .done(.error(22)) }
            switch r.x8 {
            case 400: // close only accepts named objects, including after unlink
                return .done(anonymous ? .error(22) : .value(0))
            case 401:
                guard value < Int32.max else { return .done(.error(84)) } // EOVERFLOW
                value += 1
                if let now = FileTime.now { times.changed = now }
                return waiters == 0 ? .done(.value(0)) : .posted(index)
            case 402, 403, 441:
                if let now = FileTime.now { times.access = now }
                if value != 0 {
                    value -= 1
                    return .done(.value(0))
                }
                if r.x8 == 403 { return .done(.error(35)) }
                if expired { return .done(.error(60)) }
                waiters += 1
                return .block(index)
            case 407:
                if let now = FileTime.now { times.access = now }
                return .done(UserSpace.write(r.x1, 4) { $0.put(0, UInt64(value), width: 4) }
                    ? .value(0) : .error(14))
            case 408:
                guard anonymous else { return .done(.error(22)) }
                guard waiters == 0 else { return .done(.error(16)) }
                dead = true // all aliases now reject ksem operations
                return .done(.value(0))
            default: return .done(.error(22))
            }
        }
    }

    private var objects = InlineArray<30, Object?>(repeating: nil) // SEM_MAX

    private mutating func collect(_ i: Int) {
        if objects[i]?.length == 0 && objects[i]?.descriptions == 0 && objects[i]?.waiters == 0 {
            objects[i] = nil
        }
    }

    mutating func close(_ i: Int) {
        objects[i]!.descriptions -= 1
        collect(i)
    }

    mutating func finish(_ i: Int, acquired: Bool) {
        objects[i]!.waiters -= 1
        if acquired { objects[i]!.value -= 1 }
        collect(i)
    }

    mutating func operate(_ i: Int, _ r: UserFrame, expired: Bool) -> Action {
        objects[i]!.operate(r, index: i, expired: expired)
    }

    private mutating func allocate(_ path: Span<UInt8>, _ attributes: FilePermissions,
                                   _ value: UInt32) -> ResultCode {
        for i in 0..<objects.count where objects[i] == nil {
            objects[i] = Object(attributes, value, path)
            return .value(UInt64(i))
        }
        return .error(path.isEmpty ? 28 : 23) // ENOSPC for init, ENFILE for open
    }

    // Semaphore names are exact byte strings, not paths in a mounted filesystem.
    // Permission to open or unlink an existing name requires both read and write.
    mutating func lookup(_ r: UserFrame, attributes: FilePermissions, groups: GroupSet,
                         value: UInt32) -> ResultCode {
        let unlink = r.x8 == 406
        if r.x8 == 404 || (!unlink && r.x1 == 0) { return allocate(.init(), attributes, value) }
        let flags = r.x2 & 0xffff_ffff
        return UserSpace.string(unlink ? r.x0 : r.x1, limit: 1024, tooLong: ResultCode.error(63)) { path in
            if !unlink && (path.isEmpty || path[0] != 47) { return .error(22) }
            for i in 0..<objects.count where objects[i]?.matches(path) == true {
                if !unlink && flags == 0xa00 { return .error(17) } // O_CREAT | O_EXCL
                guard objects[i]!.attributes.access(6, user: attributes.uid, groups: groups,
                                                    directory: false) == nil else { return .error(1) }
                if unlink {
                    objects[i]!.length = 0
                    collect(i)
                    return .value(0)
                }
                objects[i]!.descriptions += 1
                return .value(UInt64(i))
            }
            guard !unlink && flags & 0x200 != 0 else { return .error(2) }
            return allocate(path, attributes, value)
        } ?? .error(14)
    }

    func attributes(_ i: Int) -> FilePermissions { objects[i]!.attributes }

    mutating func change(_ i: Int, _ r: UserFrame, uid: UInt64, groups: borrowing GroupSet) -> ResultCode {
        if r.x8 == 124 {
            guard uid == 0 || uid == objects[i]!.attributes.uid else { return .error(1) }
            objects[i]!.attributes.mode = r.x1 & 0o777
            return .value(0)
        }
        guard r.x8 == 123 else { return .error(22) }
        return objects[i]!.attributes.chown(r.x1, r.x2, user: uid, groups: groups)
    }

    func stat(_ i: Int, _ address: UInt64) -> ResultCode {
        let attr = objects[i]!.attributes, times = objects[i]!.times
        return UserSpace.write(address, 224) { data in
            data.update(repeating: 0)
            data.put(24, 0o100000 | attr.mode, width: 2)
            data.put(28, attr.uid, width: 4)
            data.put(32, attr.gid, width: 4)
            times.access.store(&data, at: 48)
            times.modified.store(&data, at: 64)
            times.changed.store(&data, at: 80)
            times.birth.store(&data, at: 96)
        } ? .value(0) : .error(14)
    }
}
