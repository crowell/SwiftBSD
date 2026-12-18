// FreeBSD 15.2 sys/inotify.h. Each shared open description owns one queue.
// Watches name volatile inodes. Events own copies of names, so a rename or
// immediate slot reuse cannot change a record already waiting for a reader.
struct Inotify {
    static let access: UInt32 = 1, modify: UInt32 = 2, attrib: UInt32 = 4
    static let closeWrite: UInt32 = 8, closeRead: UInt32 = 16, open: UInt32 = 32
    static let movedFrom: UInt32 = 64, movedTo: UInt32 = 128, create: UInt32 = 256
    static let delete: UInt32 = 512, deleteSelf: UInt32 = 1024, moveSelf: UInt32 = 2048
    static let onlyDirectory: UInt32 = 0x0100_0000, noFollow: UInt32 = 0x0200_0000
    private static let createOnly: UInt32 = 0x1000_0000, add: UInt32 = 0x2000_0000
    private static let directory: UInt32 = 0x4000_0000, once: UInt32 = 0x8000_0000
    private static let ignored: UInt32 = 0x8000, overflow: UInt32 = 0x4000

    static func valid(_ mask: UInt32) -> Bool {
        mask & 0xfff != 0 && mask & ~0xb700_2fff == 0 &&
            mask & (add | createOnly) != (add | createOnly)
    }

    // devfs accepts watches but never publishes device I/O activity.
    // Keep the identity space disjoint from volatile files and roots.
    enum Subject: Equatable {
        case entry(Int)
        case devfs(UInt64)
    }

    private struct Watch {
        let node: Subject
        let id: UInt32
        var mask: UInt32
    }

    private struct Record {
        var id: UInt32 = 0, mask: UInt32 = 0, cookie: UInt32 = 0
        var name = TemporaryFile.Name()

        // The name includes a NUL and is padded to _Alignof(inotify_event).
        var size: Int { 16 + (name.count == 0 ? 0 : (name.count + 4) & ~3) }

        func matches(_ other: borrowing Record) -> Bool {
            guard id == other.id, mask == other.mask, cookie == other.cookie,
                  name.count == other.name.count else { return false }
            for i in 0..<name.count where name.bytes[i] != other.name.bytes[i] { return false }
            return true
        }

        func store(_ output: inout MutableSpan<UInt8>, at start: Int) {
            output.put(start, UInt64(id), width: 4)
            output.put(start + 4, UInt64(mask), width: 4)
            output.put(start + 8, UInt64(cookie), width: 4)
            output.put(start + 12, UInt64(size - 16), width: 4)
            for i in 0..<name.count { output[start + 16 + i] = name.bytes[i] }
        }
    }

    struct Queue {
        fileprivate var active = false
        private var watches = InlineArray<24, Watch?>(repeating: nil)
        private var nextID: UInt32 = 1
        private var records = InotifySlots<Record>(repeating: Record())
        private var head = 0
        private(set) var count = 0
        private(set) var bytes: UInt64 = 0
        private(set) var revision: UInt64 = 0

        fileprivate func pins(_ node: Int) -> Bool {
            for i in 0..<watches.count where watches.span[i]?.node == .entry(node) { return true }
            return false
        }

        mutating func watch(_ node: Subject, _ mask: UInt32) -> ResultCode {
            var empty: Int?
            for i in 0..<watches.count {
                guard var watch = watches[i] else { empty = i; continue }
                if watch.node != node { continue }
                if mask & createOnly != 0 { return .error(17) }
                watch.mask = mask & add == 0 ? mask : watch.mask | mask
                watches[i] = watch
                return .value(UInt64(watch.id))
            }
            guard let i = empty, nextID <= Int32.max else { return .error(28) }
            watches[i] = Watch(node: node, id: nextID, mask: mask)
            defer { nextID += 1 }
            return .value(UInt64(nextID))
        }

        mutating func remove(_ id: UInt32) -> ResultCode {
            for i in 0..<watches.count where watches[i]?.id == id {
                watches[i] = nil
                enqueue(Record(id: id, mask: ignored))
                return .value(0)
            }
            return .error(22)
        }

        private func slot(_ i: Int) -> Int { (head + i) % records.count }

        private mutating func enqueue(_ record: borrowing Record) {
            guard count < records.count else { return }
            if count > 0, records[slot(count - 1)].matches(record) { return }
            // Reserve one slot to tell the reader to rescan after event loss.
            let i = slot(count)
            if count == records.count - 1 {
                records[i] = Record(id: .max, mask: overflow)
            } else {
                records[i] = copy record
            }
            bytes += UInt64(records[i].size)
            count += 1
            revision &+= 1
        }

        fileprivate mutating func send(_ node: Int, _ event: UInt32, name: borrowing TemporaryFile.Name,
                                       cookie: UInt32) {
            for i in 0..<watches.count {
                guard let watch = watches[i], watch.node == .entry(node) else { continue }
                let matches = watch.mask & event != 0
                if matches {
                    enqueue(Record(id: watch.id, mask: event, cookie: cookie, name: copy name))
                }
                if event & deleteSelf != 0 || (matches && watch.mask & once != 0) {
                    watches[i] = nil
                    enqueue(Record(id: watch.id, mask: ignored))
                }
                break
            }
        }

        mutating func read(_ address: UInt64, _ length: UInt64) -> ResultCode {
            guard length <= Int.max else { return .error(22) }
            guard count > 0 else { return .error(35) }
            var n = 0, size = 0
            while n < count {
                let next = size + records[slot(n)].size
                if next > length { break }
                size = next
                n += 1
            }
            guard n > 0 else { return .error(22) }
            guard UserSpace.write(address, UInt64(size), { output in
                output.update(repeating: 0)
                var start = 0
                for i in 0..<n {
                    let index = slot(i)
                    records[index].store(&output, at: start)
                    start += records[index].size
                }
            }) else { return .error(14) }
            head = slot(n)
            count -= n
            bytes -= UInt64(size)
            return .value(UInt64(size))
        }
    }

    var queues = InlineArray<16, Queue>(repeating: Queue())
    private(set) var active = 0
    private var cookie: UInt32 = 0
    var wake = false

    mutating func allocate() -> Int? {
        for i in 0..<queues.count where !queues[i].active {
            queues[i] = Queue()
            queues[i].active = true
            active += 1
            return i
        }
        return nil
    }

    func pins(_ node: Int) -> Bool {
        if active == 0 { return false }
        for i in 0..<queues.count where queues.span[i].active && queues.span[i].pins(node) { return true }
        return false
    }

    mutating func close(_ i: Int) {
        queues[i].active = false
        active -= 1
    }

    mutating func nextCookie() -> UInt32 {
        // FreeBSD uses atomic_fetchadd_32, so the first pair carries zero.
        // The single CPU serializes updates in the syscall path.
        defer { cookie &+= 1 }
        return cookie
    }

    mutating func send(_ node: Int, _ event: UInt32, directory isDir: Bool,
                       name: borrowing TemporaryFile.Name = .init(), cookie: UInt32 = 0) {
        if active == 0 { return }
        for i in 0..<queues.count where queues[i].active {
            let previous = queues[i].revision
            queues[i].send(node, event | (isDir ? Self.directory : 0), name: name, cookie: cookie)
            if queues[i].revision != previous { wake = true }
        }
    }
}
