// FreeBSD uipc_shm.c. Names live in a kernel dictionary, not the VFS.
// A name, an open file description or a single mapped page keeps an object
// alive. Dup/fork/SCM_RIGHTS aliases share the same file description.
struct PosixSHM {
    #if hasFeature(Embedded)
    // One CPU, interrupted user tasks never run concurrently with the
    // kernel. No callback here may yield or recursively borrow this bank.
    private nonisolated(unsafe) static var bank = PosixSHM()
    #else
    private static var bank = PosixSHM()
    #endif

    static func access<T>(_ body: (inout PosixSHM) -> T) -> T {
        #if hasFeature(Embedded)
        unsafe body(&bank)
        #else
        body(&bank)
        #endif
    }

    // MAXPATHLEN includes the NUL. Interior slashes and dots are literal.
    private struct Name {
        var bytes = InlineArray<1023, UInt8>(repeating: 0)
        var length = 0

        mutating func load(_ address: UInt64) -> UInt64 {
            UserSpace.string(address, limit: 1024, tooLong: UInt64(63)) { path in
                guard path.count > 0 && path[0] == 47 else { return 22 }
                length = path.count
                for i in 0..<path.count { bytes[i] = path[i] }
                return 0
            } ?? 14
        }

        func matches(_ other: borrowing Name) -> Bool {
            guard length > 0, length == other.length else { return false }
            for i in 0..<length where bytes[i] != other.bytes[i] { return false }
            return true
        }
    }

    private struct Object {
        var name: Name
        let inode, flags: UInt64
        var attributes: FilePermissions
        var times: FileTimes
        var seals: UInt64
        var length = 0
        var descriptions = 1
        var mapped = 0
        var writable = 0
        #if NATIVE_DISK && hasFeature(Embedded)
        var native: Int?
        var writeback = false
        #endif
    }

    private var nextInode: UInt64 = 1
    #if (XFCE && PACKAGES) || NATIVE_DISK
    // Browser and compositor IPC keep many small anonymous objects alive.
    private typealias Slots<T> = InlineArray<128, T>
    #else
    private typealias Slots<T> = InlineArray<16, T>
    #endif
    private var objects = Slots<Object?>(repeating: nil)
    private var pages = Slots<UserSpace.SharedPages>(repeating: UserSpace.SharedPages())
    // Indexed only by the kernel frame allocator. A zero is not a POSIX
    // object. System V mappings have a different attachment lifetime.
    private var owners = FrameAllocator.Owners(repeating: 0)

    private func lookup(_ name: borrowing Name) -> Int? {
        for i in 0..<objects.count where objects[i]?.name.matches(name) == true { return i }
        return nil
    }

    private mutating func collect(_ i: Int) {
        guard objects[i]?.name.length == 0, objects[i]?.descriptions == 0,
              objects[i]?.mapped == 0 else { return }
        #if NATIVE_DISK && hasFeature(Embedded)
        if let node = objects[i]?.native {
            // Never lose a failed write on the final munmap. Keep the
            // inode pinned for a subsequent sync and propagate its error.
            guard flushNative(i) else { return }
            NativeFiles.pin(node, -1)
        }
        #endif
        for j in 0..<pages[i].count { owners[pages[i].frame(j)] = 0 }
        pages[i].destroy()
        objects[i] = nil
    }

    mutating func close(_ i: Int) {
        objects[i]!.descriptions -= 1
        collect(i)
    }

    mutating func named(_ r: UserFrame, mask: UInt64, uid: UInt64, groups: GroupSet) -> ResultCode {
        let open = r.x8 == 571 || r.x8 == 482
        let flags = r.x1 & 0xffff_ffff
        let options = r.x8 == 571 ? r.x3 & 0xffff_ffff : 0
        let rename = r.x8 == 572
        let how = r.x2 & 0xffff_ffff
        let anonymous = open && r.x0 == 1
        if open {
            guard flags & ~0x0810_0e03 == 0, flags & 1 == 0, options <= 7 else { return .error(22) }
            guard options & 4 == 0 else { return .error(25) } // no large-page pager
            guard !anonymous || flags & 2 != 0 else { return .error(22) }
        } else if rename && (how > 2 || r.x0 == 1 || r.x1 == 1) {
            return .error(22)
        }
        var source = Name(), destination = Name()
        if !anonymous {
            let error = source.load(r.x0)
            guard error == 0 else { return .error(error) }
        }
        if rename {
            let error = destination.load(r.x1)
            guard error == 0 else { return .error(error) }
            if source.matches(destination) { return .value(0) }
        }
        guard let i = lookup(source) else {
            guard open && (anonymous || flags & 0x200 != 0) else { return .error(2) }
            for j in 0..<objects.count where objects[j] == nil {
                let now = FileTime.now ?? FileTime()
                let times = FileTimes(access: now, modified: now, changed: now, birth: now)
                let attrs = FilePermissions(uid: uid, gid: groups.effective, mode: r.x2 & ~mask & 0o777)
                objects[j] = Object(name: source, inode: nextInode, flags: options, attributes: attrs,
                                    times: times, seals: options & 1 == 0 ? 1 : 0)
                nextInode &+= 1
                return .value(UInt64(j))
            }
            return .error(23)
        }

        let target = rename ? lookup(destination) : nil
        if open && flags & 0xa00 == 0xa00 || rename && how == 1 && target != nil { return .error(17) }
        if options != 0 && options != objects[i]!.flags { return .error(22) }
        let access: UInt64 = open && flags & 2 == 0 ? 4 : 6
        if let error = objects[i]!.attributes.access(access, user: uid, groups: groups, directory: false) {
            return .error(error)
        }
        if open {
            if flags & 0x402 == 0x402, case .error(let error) = truncate(i, length: 0) { return .error(error) }
            if options & 1 == 0 { objects[i]!.seals |= 1 }
            objects[i]!.descriptions += 1
            return .value(UInt64(i))
        }

        // Validate both sides before changing either dictionary entry.
        if let target {
            if let error = objects[target]!.attributes.access(6, user: uid, groups: groups, directory: false) {
                return .error(error)
            }
            objects[target]!.name = how == 2 ? source : Name()
            collect(target)
        }
        objects[i]!.name = destination
        collect(i)
        return .value(0)
    }

    func inode(_ i: Int) -> UInt64 { objects[i]!.inode }
    func length(_ i: Int) -> UInt64 { UInt64(objects[i]!.length) }
    func mode(_ i: Int) -> UInt64 { objects[i]!.attributes.mode }

    func stat(_ i: Int, _ address: UInt64) -> ResultCode {
        let object = objects[i]!
        return UserSpace.write(address, 224) { out in
            out.update(repeating: 0)
            out.put(0, 6)
            out.put(8, object.inode)
            out.put(16, 1)
            out.put(24, 0o100000 | object.attributes.mode, width: 2)
            out.put(28, object.attributes.uid, width: 4)
            out.put(32, object.attributes.gid, width: 4)
            object.times.access.store(&out, at: 48)
            object.times.modified.store(&out, at: 64)
            object.times.changed.store(&out, at: 80)
            object.times.birth.store(&out, at: 96)
            out.put(112, UInt64(object.length))
            out.put(120, UInt64(pages[i].count * 8))
            out.put(128, 4096, width: 4)
        } ? .value(0) : .error(14)
    }

    mutating func change(_ i: Int, _ r: UserFrame, uid: UInt64, groups: GroupSet) -> ResultCode {
        if r.x8 == 123 { return objects[i]!.attributes.chown(r.x1, r.x2, user: uid, groups: groups) }
        guard r.x8 == 124 else { return .error(45) }
        guard uid == 0 || uid == objects[i]!.attributes.uid else { return .error(1) }
        objects[i]!.attributes.mode = r.x1 & 0o777
        return .value(0)
    }

    mutating func seal(_ i: Int, _ r: UserFrame, writable: Bool) -> ResultCode {
        if r.x1 == 20 { return .value(objects[i]!.seals) }
        let flags = r.x2 & 0xffff_ffff
        guard flags <= 15 else { return .error(22) }
        guard writable, objects[i]!.seals & 1 == 0 else { return .error(1) }
        if flags & 8 != 0 && objects[i]!.writable != 0 { return .error(16) }
        objects[i]!.seals |= flags
        return .value(0)
    }

    mutating func truncate(_ i: Int, length: UInt64) -> ResultCode {
        guard length <= Int.max else { return .error(22) }
        let old = objects[i]!.length
        if length == old { return .value(0) }
        let shrink = length < old
        guard objects[i]!.seals & (shrink ? 2 : 4) == 0 else { return .error(1) }
        guard length <= FrameAllocator.sharedLimit else { return .error(27) }
        // Without a SIGBUS pager, never recycle a page under a live mapping.
        if shrink && objects[i]!.mapped != 0 { return .error(16) }
        let bytes = Int(length)
        let count = (bytes + 4095) / 4096
        let was = pages[i].count
        if count < was {
            for j in count..<was { owners[pages[i].frame(j)] = 0 }
        }
        guard pages[i].resize(count) else { return .error(12) }
        if count > was {
            for j in was..<count { owners[pages[i].frame(j)] = UInt8(i + 1) }
        }
        // Never expose stale bytes from the tail of a partial last page.
        let boundary = min(old, bytes)
        if boundary & 4095 != 0 { pages[i].clearTail(from: boundary) }
        objects[i]!.length = bytes
        if let now = FileTime.now { objects[i]!.times.touch(now) }
        return .value(0)
    }

    mutating func transfer(_ i: Int, at offset: Int, address: UInt64, count: UInt64,
                           writing: Bool) -> ResultCode {
        guard offset >= 0, count <= Int.max else { return .error(22) }
        if writing {
            guard objects[i]!.seals & 8 == 0 else { return .error(1) }
            if objects[i]!.flags & 2 != 0 && UInt64(offset) + count > length(i) {
                guard count <= Int.max - offset else { return .error(27) }
                if case .error(let error) = truncate(i, length: UInt64(offset) + count) { return .error(error) }
            }
        }
        let n = min(Int(count), max(0, objects[i]!.length - offset))
        guard n > 0 else { return .value(0) }
        guard pages[i].transfer(at: offset, address: address, count: n, writing: writing)
        else { return .error(14) }
        return .value(UInt64(n))
    }

    func owns(_ frame: Int) -> Bool { owners[frame] != 0 }

    mutating func alias(_ frame: Int, writable: Bool, adding: Bool) {
        let key = owners[frame]
        if key == 0 { return } // System V, handled by its own attachment table
        let i = Int(key) - 1
        let delta = adding ? 1 : -1
        objects[i]!.mapped += delta
        if writable { objects[i]!.writable += delta }
        if !adding { collect(i) }
    }

    #if hasFeature(Embedded)
    func sendFile(_ i: Int, at offset: Int, count: Int, endpoint: SendFile.Target) -> ResultCode {
        let n = min(count, objects[i]!.length - offset)
        guard n > 0 else { return .value(0) }
        return pages[i].withChunk(at: offset, count: n) { endpoint.send($0) } ?? .error(5)
    }

    // MAP_ANON | MAP_SHARED has no name or fd. Reuse the frame owner
    // table to retain aliases across fork and free on the last unmap.
    mutating func anonymous(at va: UInt64, size: UInt64, prot: UInt64) -> ResultCode {
        guard size <= FrameAllocator.sharedLimit else { return .error(12) }
        for i in 0..<objects.count where objects[i] == nil {
            objects[i] = Object(name: Name(), inode: 0, flags: 0, attributes: .init(), times: .init(), seals: 1)
            defer { close(i) }
            if case .error(let e) = truncate(i, length: size) { return .error(e) }
            return map(i, writable: true, at: va, offset: 0, size: size, prot: prot, shared: true)
        }
        return .error(12)
    }

    mutating func map(_ i: Int, writable: Bool, at va: UInt64, offset: UInt64,
                      size: UInt64, prot: UInt64, shared: Bool) -> ResultCode {
        let ceiling = writable && objects[i]!.seals & 8 == 0
        guard prot & 4 == 0, !shared || prot & 2 == 0 || ceiling else { return .error(13) }
        let room = UInt64(pages[i].count) * 4096
        guard offset & 4095 == 0, offset < room, size > 0, size <= room - offset else { return .error(22) }
        let count = (Int(size) + 4095) / 4096
        guard pages[i].map(va, start: Int(offset / 4096), count: count, prot: prot,
                           writable: ceiling, shared: shared) else { return .error(12) }
        if shared {
            objects[i]!.mapped += count
            if ceiling { objects[i]!.writable += count }
        }
        if let now = FileTime.now { objects[i]!.times.access = now }
        return .value(va)
    }
    #endif
}

#if NATIVE_DISK && hasFeature(Embedded)
// File mappings share the same frame ownership and alias accounting as
// POSIX shm. The pinned native vnode supplies backing I/O, never a pathname
// in the shm namespace. Descriptor I/O sees even unsynced user stores.
extension PosixSHM {
    private func nativeSlot(_ inode: UInt64) -> Int? {
        for i in 0..<objects.count where objects[i]?.native != nil && objects[i]?.inode == inode { return i }
        return nil
    }

    func hasNative(_ inode: UInt64) -> Bool { nativeSlot(inode) != nil }

    mutating func mapNative(_ node: Int, writable: Bool, at va: UInt64, offset: UInt64,
                            size: UInt64, prot: UInt64) -> ResultCode {
        guard let file = NativeFiles.stat(node), offset & 4095 == 0, offset < file.size,
              size > 0, size <= ((file.size + 4095) & ~4095) - offset else { return .error(22) }
        let i: Int
        if let slot = nativeSlot(file.inode) {
            i = slot
        } else {
            var slot = 0
            while slot < objects.count && objects[slot] != nil { slot += 1 }
            guard slot < objects.count else { return .error(12) }
            i = slot
            NativeFiles.snapshotEpoch.advance()
            NativeFiles.pin(node, 1)
            objects[i] = Object(name: Name(), inode: file.inode, flags: 0, attributes: .init(),
                                times: .init(), seals: 1, descriptions: 0, native: node)
        }
        defer { collect(i) }
        // Grow the cached prefix on demand. SQLite can append another
        // region to a WAL index while earlier regions are still mapped.
        let length = Int(min(file.size, (offset + size + 4095) & ~4095))
        let old = objects[i]!.length
        if length > old {
            let was = pages[i].count
            guard pages[i].resize((length + 4095) / 4096) else { return .error(12) }
            var buffer = InlineArray<4096, UInt8>(repeating: 0)
            var at = old
            while at < length {
                let n = min(length - at, 4096 - at % 4096)
                var part = buffer.mutableSpan._consumingExtracting(0..<n)
                guard NativeFiles.readDisk(node, offset: UInt64(at), into: &part) == n,
                      pages[i].writeChunk(at: at, bytes: part.span) else {
                    _ = pages[i].resize(was)
                    if old % 4096 != 0 { pages[i].clearTail(from: old) }
                    return .error(5)
                }
                at += n
            }
            for j in was..<pages[i].count { owners[pages[i].frame(j)] = UInt8(i + 1) }
            objects[i]!.length = length
        }
        let result = map(i, writable: writable, at: va, offset: offset, size: size, prot: prot, shared: true)
        if writable, case .value = result { objects[i]!.writeback = true }
        return result
    }

    // Stage one page before writing to a potentially aliased user buffer.
    func readNative(_ inode: UInt64, offset: UInt64, into output: inout MutableSpan<UInt8>) -> Int? {
        guard let i = nativeSlot(inode), offset < objects[i]!.length else { return nil }
        let n = min(output.count, objects[i]!.length - Int(offset))
        var buffer = InlineArray<4096, UInt8>(repeating: 0)
        var done = 0
        while done < n {
            let count = pages[i].withChunk(at: Int(offset) + done, count: n - done) { bytes in
                for j in 0..<bytes.count { buffer[j] = bytes[j] }
                return bytes.count
            }!
            for j in 0..<count { output[done + j] = buffer[j] }
            done += count
        }
        return done
    }

    mutating func wroteNative(_ inode: UInt64, offset: UInt64, from bytes: Span<UInt8>) {
        guard let i = nativeSlot(inode), offset < objects[i]!.length else { return }
        let length = min(bytes.count, objects[i]!.length - Int(offset))
        var buffer = InlineArray<4096, UInt8>(repeating: 0)
        var done = 0
        while done < length {
            let at = Int(offset) + done
            let n = min(4096 - at % 4096, length - done)
            for j in 0..<n { buffer[j] = bytes[done + j] }
            let ok = pages[i].writeChunk(at: at, bytes: buffer.span.extracting(0..<n))
            precondition(ok)
            done += n
        }
    }

    private func flushNative(_ i: Int) -> Bool {
        guard let object = objects[i], let node = object.native, object.writeback else { return true }
        var buffer = InlineArray<4096, UInt8>(repeating: 0)
        // Compare before writing. Clean pages must not consume ZIL records.
        // Keep checking after msync because a writable alias can faultlessly
        // modify the same frame again until it is unmapped.
        for j in 0..<pages[i].count {
            let at = j * 4096
            let n = min(object.length - at, 4096)
            var part = buffer.mutableSpan._consumingExtracting(0..<n)
            guard NativeFiles.readDisk(node, offset: UInt64(at), into: &part) == n else { return false }
            guard pages[i].withChunk(at: at, count: n, { data in
                var first = 0
                while first < n && part[first] == data[first] { first += 1 }
                if first == n { return true }
                var end = n
                while end > first && part[end - 1] == data[end - 1] { end -= 1 }
                while first < end {
                    guard let wrote = NativeFiles.writeDisk(node, offset: UInt64(at + first),
                                                            from: data.extracting(first..<end)), wrote > 0 else { return false }
                    first += wrote
                }
                return true
            }) == true else { return false }
        }
        return true
    }

    static func syncNative(inode: UInt64? = nil) -> Bool {
        access { bank in
            for i in 0..<bank.objects.count where bank.objects[i]?.native != nil {
                if let inode, bank.objects[i]?.inode != inode { continue }
                guard bank.flushNative(i) else { return false }
                if bank.objects[i]?.mapped == 0 {
                    bank.objects[i]!.writeback = false
                    bank.collect(i)
                }
            }
            return true
        }
    }
}
#endif
