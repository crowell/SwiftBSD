import Foundation

// Run only on the disposable, unpartitioned pools created by zfs_write.py.
private final class Disk {
    private let file: FileHandle
    let sectors: UInt64 = 4 << 21
    var written: [UInt64] = []
    private var seen = Set<UInt64>()
    var reads = 0
    var batchReads = 0
    var lost: UInt64?
    var corrupt: UInt64?
    var blank: UInt64?
    var flushes = 0, submissions = 0

    init(_ name: String = "swiftwrite.img") throws {
        let url = URL(fileURLWithPath: name)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        precondition(attrs[.type] as? FileAttributeType == .typeRegular)
        file = name == "swiftwrite.img" ? try FileHandle(forUpdating: url) : try FileHandle(forReadingFrom: url)
        let length = try file.seekToEnd()
        precondition(length == sectors * 512)
    }

    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        precondition(!bytes.isEmpty && bytes.count <= 81920 && bytes.count % 512 == 0)
        precondition(sector < sectors && UInt64(bytes.count / 512) <= sectors - sector)
        let end = sector + UInt64(bytes.count / 512)
        if let lost, sector <= lost && lost < end { return false }
        if bytes.count == 65536 && seen.contains(sector) {
            precondition((sector - 8192) >> 15 == (end - 1 - 8192) >> 15)
            batchReads += 1
        }
        try! file.seek(toOffset: sector * 512)
        let data = [UInt8](try! file.read(upToCount: bytes.count)!)
        precondition(data.count == bytes.count)
        for i in 0..<bytes.count { bytes[i] = data[i] }
        reads += 1
        if let blank, sector <= blank && blank < end {
            let start = Int(blank - sector) * 512
            for i in start..<min(bytes.count, start + 8192) { bytes[i] = 0 }
        }
        if let corrupt, sector <= corrupt && corrupt < end {
            bytes[Int(corrupt - sector) * 512 + 480] ^= 1
        }
        return true
    }

    func write(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        let end = sector + UInt64(bytes.count / 512)
        precondition(sector >= 8192 && end <= sectors - 1024 && sector % 8 == 0)
        if written.isEmpty {
            precondition(bytes.count == 4096)
        } else {
            precondition((8192...65536).contains(bytes.count) && bytes.count % 8192 == 0)
            precondition((sector - 8192) >> 15 == (end - 1 - 8192) >> 15)
        }
        for slot in stride(from: sector, to: end, by: 16) {
            precondition(seen.insert(slot).inserted)
            written.append(slot)
        }
        try! file.seek(toOffset: sector * 512)
        let original = try! file.read(upToCount: bytes.count)!
        precondition(original.count == bytes.count && original.allSatisfy { $0 == 0 })
        try! file.seek(toOffset: sector * 512)
        let data = Data((0..<bytes.count).map { bytes[$0] })
        try! file.write(contentsOf: data)
        submissions += 1
        return true
    }

    func flush() -> Bool {
        try! file.synchronize()
        flushes += 1
        return true
    }

    func open() -> ZFS? { ZFS.open(sectors: sectors, read: read) }

    func contents(_ path: String, _ pool: ZFS, offset: UInt64 = 0) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0xfe, count: 8192)
        var output = bytes.mutableSpan
        guard let n = pool.read(path.utf8Span.span, offset: offset, into: &output, read: read)
            else { return nil }
        precondition(n <= bytes.count && bytes[n...].allSatisfy { $0 == 0xfe })
        return Array(bytes.prefix(n))
    }
}

// Simulate persistence at sector granularity on top of the clean fixture.
// Never write the injected failures to the backing pool.
private final class Trial {
    enum Fault: Equatable { case none, read(Int), corrupt(Int), write(Int), flush(Int) }
    let disk: Disk
    let fault: Fault
    var changes: [(sector: UInt64, data: [UInt8])]
    var reads = 0, writes = 0, flushes = 0
    var damageByte: Int?

    init(_ disk: Disk, after previous: Trial? = nil, fault: Fault = .none) {
        self.disk = disk
        self.fault = fault
        changes = previous?.changes ?? []
    }

    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        reads += 1
        if fault == .read(reads) || !disk.read(sector, into: &bytes) { return false }
        for (start, data) in changes {
            let lo = max(sector, start)
            let hi = min(sector + UInt64(bytes.count / 512), start + UInt64(data.count / 512))
            if hi <= lo { continue }
            for i in 0..<Int(hi - lo) * 512 {
                bytes[Int(lo - sector) * 512 + i] = data[Int(lo - start) * 512 + i]
            }
        }
        if fault == .corrupt(reads) {
            // The MOS pointer check covers the start of its sector.
            bytes[damageByte ?? (bytes.count == 512 && sector != 255 ? 16 : bytes.count - 1)] ^= 1
        }
        return true
    }

    func write(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        writes += 1
        let end = sector + UInt64(bytes.count / 512)
        for (start, data) in changes {
            precondition(end <= start || start + UInt64(data.count / 512) <= sector)
        }
        // Even a failed submission may have reached the device.
        changes.append((sector, (0..<bytes.count).map { bytes[$0] }))
        return fault != .write(writes)
    }

    func flush() -> Bool {
        flushes += 1
        return fault != .flush(flushes)
    }

    func open() -> ZFS? { ZFS.open(sectors: disk.sectors, read: read) }
}

@main
struct ZFSWriteTests {
    static let path = "/root/swiftbsd.txt"
    static let newPath = "/root/created.txt"

    private static func change(_ disk: Disk) {
        var pool = disk.open()!
        precondition(pool.writable && disk.contents(path, pool) == Array("sample\n".utf8))
        let original = pool.info(path.utf8Span.span, read: disk.read)!
        let protected = "/root/protected".utf8Span.span
        let locked = pool.info(protected, read: disk.read)!
        precondition(!pool.truncate(locked, size: 0, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.unlink(protected, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.rename(path.utf8Span.span, to: protected, read: disk.read,
                                  write: disk.write, flush: disk.flush))
        precondition(pool.create("/root/locked/child".utf8Span.span, mode: 0o644, uid: 0, gid: 0,
                                 read: disk.read, write: disk.write, flush: disk.flush) == nil)
        let pattern = [UInt8](repeating: 0x61, count: 4096)
        precondition(!pool.write(original, offset: .max, from: pattern.span,
                                 read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.truncate(original, size: .max, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.create(path.utf8Span.span, mode: 0o644, uid: 0, gid: 0,
                                 read: disk.read, write: disk.write, flush: disk.flush) == nil)
        precondition(disk.written.isEmpty)
        precondition(pool.write(original, offset: 0, from: pattern.span, read: disk.read,
                                write: disk.write, flush: disk.flush))
        precondition(disk.contents(path, pool) == pattern)
        let changed = pool.info(path.utf8Span.span, read: disk.read)!
        precondition(changed.allocatedBlocks == nil)
        precondition(pool.truncate(original, size: 1, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.truncate(original, size: 5, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(disk.contents(path, pool) == [97, 0, 0, 0, 0])
        precondition(pool.truncate(original, size: 0, read: disk.read, write: disk.write, flush: disk.flush))
        let truncated = pool.info(path.utf8Span.span, read: disk.read)!
        precondition(truncated.allocatedBlocks == nil && truncated.size == 0)
        precondition(pool.write(original, offset: 0, from: "SwiftBSD ZFS\n".utf8Span.span, read: disk.read,
                                write: disk.write, flush: disk.flush))
        let added = pool.create(newPath.utf8Span.span, mode: 0o644, uid: 0, gid: 0,
                                read: disk.read, write: disk.write, flush: disk.flush)!
        precondition(added.mode == 0o100644 && added.size == 0 && added.object != original.object)
        precondition(pool.write(added, offset: 0, from: "SwiftBSD created".utf8Span.span,
                                read: disk.read, write: disk.write, flush: disk.flush))
        pool = disk.open()!
        precondition(pool.writable)
        precondition(pool.create(newPath.utf8Span.span, mode: 0o644, uid: 0, gid: 0,
                                 read: disk.read, write: disk.write, flush: disk.flush) == nil)
        precondition(pool.write(added, offset: 16, from: " twice\n".utf8Span.span,
                                read: disk.read, write: disk.write, flush: disk.flush))
        precondition(disk.written.count == 9 && disk.flushes == 9)
        pool = disk.open()!
        var names = 0
        precondition(pool.visitCreated(in: "/root".utf8Span.span, read: disk.read) { name, attrs in
            precondition(attrs.object == added.object && attrs.size == 23)
            precondition(name.zfsEquals("created.txt".utf8Span.span))
            names += 1
            return true
        })
        precondition(names == 1)
        for sector in disk.written {
            disk.corrupt = sector
            precondition(disk.open() == nil)
        }
        disk.corrupt = nil
        for sector in disk.written.dropLast() {
            disk.blank = sector
            precondition(disk.open() == nil)
        }
        disk.blank = nil
        disk.corrupt = disk.written.last
        precondition(disk.contents(newPath, pool) == nil)
        disk.corrupt = disk.written.last! + 16
        precondition(!pool.truncate(added, size: 0, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.writable && disk.written.count == 9)
        disk.corrupt = nil
        pool = disk.open()!
        // Changed label, corrupted predecessor and occupied successor
        // must all stop writes before any submission to the device.
        for sector in [UInt64(255), disk.written.last!, disk.written.last! + 32] {
            disk.corrupt = sector
            precondition(!pool.truncate(added, size: 0, read: disk.read, write: disk.write, flush: disk.flush))
            precondition(!pool.writable && disk.written.count == 9)
            disk.corrupt = nil
            pool = disk.open()!
        }
        let child = "/root/dir/file"
        let directory = pool.mkdir("/root/dir".utf8Span.span, mode: 0o755, uid: 0, gid: 0,
                                   read: disk.read, write: disk.write, flush: disk.flush)!
        precondition(directory.directory && directory.size == 2 && directory.links == 2)
        precondition(!pool.unlink("/root/dir".utf8Span.span, read: disk.read, write: disk.write, flush: disk.flush))
        let temporary = pool.create(child.utf8Span.span, mode: 0o600, uid: 0, gid: 0,
                                    read: disk.read, write: disk.write, flush: disk.flush)!
        precondition(pool.write(temporary, offset: 0, from: "discard".utf8Span.span,
                                read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.unlink(child.utf8Span.span, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.unlink("/root/obsolete".utf8Span.span, read: disk.read, write: disk.write, flush: disk.flush))
        pool = disk.open()!
        precondition(pool.info(child.utf8Span.span, read: disk.read) == nil)
        precondition(pool.info("/root/obsolete".utf8Span.span, read: disk.read) == nil)
        precondition(!pool.truncate(temporary, size: 1, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.unlink(child.utf8Span.span, read: disk.read, write: disk.write, flush: disk.flush))
        let replacement = pool.create(child.utf8Span.span, mode: 0o644, uid: 0, gid: 0,
                                      read: disk.read, write: disk.write, flush: disk.flush)!
        precondition(replacement.object != temporary.object)
        precondition(pool.write(replacement, offset: 0, from: "replacement".utf8Span.span,
                                read: disk.read, write: disk.write, flush: disk.flush))
        var visits = 0
        precondition(pool.visit(in: "/root/dir".utf8Span.span, read: disk.read) { name, file in
            precondition(name.zfsEquals("file".utf8Span.span) && file.object == replacement.object)
            visits += 1
            return true
        })
        precondition(visits == 1)

        // Cross a 32-slot dnode block boundary, reopening with an
        // uncommitted creation in the directory before the next append.
        for i in 0..<40 {
            let path = "/root/name-\(i)"
            let file = pool.create(path.utf8Span.span, mode: 0o600, uid: 0, gid: 0,
                                   read: disk.read, write: disk.write, flush: disk.flush)!
            precondition(pool.write(file, offset: 0, from: path.utf8Span.span, read: disk.read,
                                    write: disk.write, flush: disk.flush))
            if i == 0 { pool = disk.open()! }
        }
    }

    private static func move(_ disk: Disk) {
        var pool = disk.open()!
        let parent = "/root"
        let dir = "/root/empty"
        let first = "/root/first"
        let second = "/root/second"
        let third = "/root/third"
        let old = pool.info(first.utf8Span.span, read: disk.read)!
        let replaced = pool.info(second.utf8Span.span, read: disk.read)!
        let count = disk.written.count
        precondition(!pool.rmdir("/root/dir".utf8Span.span, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.rename(first.utf8Span.span, to: "/root/locked/file".utf8Span.span,
                                  read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.rename(first.utf8Span.span, to: dir.utf8Span.span,
                                  read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.rename(first.utf8Span.span, to: first.utf8Span.span,
                                 read: disk.read, write: disk.write, flush: disk.flush))
        precondition(disk.written.count == count)
        precondition(pool.rmdir(dir.utf8Span.span, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.mkdir(dir.utf8Span.span, mode: 0o755, uid: 0, gid: 0, read: disk.read,
                                write: disk.write, flush: disk.flush) != nil)
        precondition(pool.rmdir(dir.utf8Span.span, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.rename(first.utf8Span.span, to: second.utf8Span.span,
                                 read: disk.read, write: disk.write, flush: disk.flush))
        pool = disk.open()!
        precondition(!pool.truncate(replaced, size: 0, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.info(first.utf8Span.span, read: disk.read) == nil)
        precondition(pool.info(second.utf8Span.span, read: disk.read)?.object == old.object)
        precondition(pool.rename(second.utf8Span.span, to: third.utf8Span.span,
                                 read: disk.read, write: disk.write, flush: disk.flush))
        let staged = pool.create(first.utf8Span.span, mode: 0o644, uid: 0, gid: 0, read: disk.read,
                                 write: disk.write, flush: disk.flush)!
        precondition(pool.write(staged, offset: 0, from: "staged".utf8Span.span,
                                read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.rename(first.utf8Span.span, to: second.utf8Span.span,
                                 read: disk.read, write: disk.write, flush: disk.flush))
        pool = disk.open()!
        var seen = 0
        precondition(pool.visit(in: parent.utf8Span.span, read: disk.read) { name, file in
            if name.zfsEquals("third".utf8Span.span) { precondition(file.object == old.object); seen += 1 }
            if name.zfsEquals("second".utf8Span.span) { precondition(file.object == staged.object); seen += 1 }
            precondition(!name.zfsEquals("first".utf8Span.span) && !name.zfsEquals("empty".utf8Span.span))
            return true
        })
        precondition(seen == 2)
        precondition(disk.written.count == count + 8)
    }

    // Larger than a 256 MiB metaslab and the former 1024-record log.
    // Exercise multi-block appends and reads across both ZIL and index
    // boundaries. Recheck the whole payload independently in FreeBSD.
    private static let bulk = "/root/catalogue"
    private static let size = (256 << 20) + 131072
    private static func pattern() -> [UInt8] {
        (0..<131072).map { UInt8(truncatingIfNeeded: $0 ^ ($0 >> 8) ^ ($0 >> 15)) }
    }

    private static func batches(_ disk: Disk) {
        let unit = ZFS.maxWriteSize
        let bytes = Array(pattern().prefix(10 * unit + 37))
        let base = Trial(disk)
        var seed = base.open()!
        let name = "/root/batch".utf8Span.span
        let file = seed.create(name, mode: 0o600, uid: 0, gid: 0, read: base.read,
                               write: base.write, flush: base.flush)!
        precondition(base.changes.map { $0.data.count } == [4096, 8192])

        func check(_ pool: inout ZFS, _ trial: Trial, _ count: Int) {
            var output = [UInt8](repeating: 0, count: bytes.count)
            var target = output.mutableSpan
            precondition(pool.read(file, offset: 0, into: &target, read: trial.read) == count)
            precondition(output.prefix(count).elementsEqual(bytes.prefix(count)))
            precondition(pool.info(name, read: trial.read)?.size == UInt64(count))
        }

        // Return the log window first, followed by the two identity
        // sectors. A grouped submission error is final. Only an unsupported
        // transport can retry validation using individual reads.
        for fault in 0...5 {
            let grouped = Trial(disk, after: base)
            var groups = 0
            let readSet: ZFSValidationRead = { label, uber, start, pair, window in
                groups += 1
                if fault == 1 { return nil }
                if fault == 2 { return false }
                guard grouped.read(start, into: &window) else { return false }
                do {
                    var b = pair._mutatingExtracting(512..<1024)
                    guard grouped.read(uber, into: &b) else { return false }
                }
                do {
                    var a = pair._mutatingExtracting(0..<512)
                    guard grouped.read(label, into: &a) else { return false }
                }
                if fault == 3 { pair[480] ^= 1 }
                if fault == 4 { pair[512 + 16] ^= 1 }
                if fault == 5 { window[window.count - 1] ^= 1 }
                return true
            }
            var live = ZFS.open(sectors: disk.sectors, validationRead: readSet, read: grouped.read)!
            let issued = live.writeSome(file, offset: 0, from: bytes.span,
                                        read: grouped.read, write: grouped.write, flush: grouped.flush)
            if fault < 2 {
                precondition(issued == bytes.count && groups == 2 && grouped.writes == 2)
                check(&live, grouped, bytes.count)
            } else {
                precondition(issued == nil && groups == 1 && !live.writable && grouped.writes == 0)
            }
        }

        // A single record now checks the previous record, destination
        // and blank successor in one read. Reject corruption in each one.
        for slot in 0..<3 {
            let trial = Trial(disk, after: base, fault: .corrupt(3))
            trial.damageByte = 8192 * slot + 480
            var active = seed
            precondition(!active.truncate(file, size: 17, read: trial.read,
                                          write: trial.write, flush: trial.flush))
            precondition(!active.writable && trial.writes == 0 && trial.flushes == 0)
        }
        let single = Trial(disk, after: base)
        var one = seed
        precondition(one.truncate(file, size: 17, read: single.read, write: single.write, flush: single.flush))
        precondition(single.reads == 4 && single.writes == 1 && single.flushes == 1)

        let ok = Trial(disk, after: base)
        var pool = seed
        precondition(pool.write(file, offset: 0, from: bytes.span,
                                read: ok.read, write: ok.write, flush: ok.flush))
        precondition(ok.changes.map { $0.data.count } == [4096, 8192, 65536, 24576])
        // Both batches validate both neighbours in the same request.
        precondition(ok.reads == 8 && ok.writes == 2 && ok.flushes == 2)
        check(&pool, ok, bytes.count)
        var recovered = ok.open()!
        check(&recovered, ok, bytes.count)

        for group in 0..<2 {
            var faults: [Trial.Fault] = [.write(group + 1), .flush(group + 1)]
            let reads = 4
            for i in 1...reads {
                faults.append(.read(group * reads + i))
                faults.append(.corrupt(group * reads + i))
            }
            for fault in faults {
                let trial = Trial(disk, after: base, fault: fault)
                var active = seed
                let n = active.writeSome(file, offset: 0, from: bytes.span, read: trial.read,
                                         write: trial.write, flush: trial.flush)
                precondition(n == (group == 0 ? nil : 8 * unit))
                precondition(!active.writable && active.pendingTransactions == 1 + group * 8)
                let issued = trial.writes
                switch fault {
                case .write: precondition(issued == group + 1 && trial.flushes == group)
                case .flush: precondition(issued == group + 1 && trial.flushes == group + 1)
                case .read(let index), .corrupt(let index):
                    let expected = group + (index == group * reads + reads ? 1 : 0)
                    precondition(issued == expected && trial.flushes == expected)
                case .none: preconditionFailure()
                }
                precondition(!active.truncate(file, size: 0, read: trial.read,
                                              write: trial.write, flush: trial.flush))
                precondition(trial.writes == issued)
                check(&active, trial, group * 8 * unit)
            }
        }

        // Damage every block of each validation request, including
        // the predecessor and successor of a full eight-record batch.
        for group in 0..<2 {
            for slot in 0..<(group == 0 ? 10 : 5) {
                let trial = Trial(disk, after: base, fault: .corrupt(4 * group + 3))
                trial.damageByte = 8192 * slot + 480
                var active = seed
                let n = active.writeSome(file, offset: 0, from: bytes.span, read: trial.read,
                                         write: trial.write, flush: trial.flush)
                precondition(n == (group == 0 ? nil : 8 * unit) && !active.writable)
                precondition(trial.writes == group && trial.flushes == group)
                check(&active, trial, group * 8 * unit)
            }
        }

        // All exact interruption points are recoverable prefixes. A torn
        // record or surviving suffix after a blank must fail closed.
        for saved in 0...8 {
            let crash = Trial(disk, after: ok)
            crash.changes.removeLast()
            crash.changes[2].data = Array(crash.changes[2].data.prefix(saved * 8192))
            var prefix = crash.open()!
            precondition(prefix.writable && prefix.pendingTransactions == 1 + saved)
            check(&prefix, crash, saved * unit)
        }
        let hole = Trial(disk, after: ok)
        hole.changes.removeLast()
        for i in 0..<(7 * 8192) { hole.changes[2].data[i] = 0 }
        precondition(hole.open() == nil)
        let torn = Trial(disk, after: ok)
        torn.changes.removeLast()
        torn.changes[2].data.removeLast(512)
        precondition(torn.open() == nil)

        // The existing head must be durable and verified independently
        // before any of the data records can be submitted.
        let first = Trial(disk, fault: .flush(1))
        var clean = first.open()!
        let original = clean.info(path.utf8Span.span, read: first.read)!
        precondition(!clean.write(original, offset: 0, from: bytes.span,
                                  read: first.read, write: first.write, flush: first.flush))
        precondition(!clean.writable && clean.pendingTransactions == 0)
        precondition(first.writes == 1 && first.flushes == 1 && first.changes[0].data.count == 4096)
        precondition(first.open()?.pendingTransactions == 0)
        print("ZFS batch failures, durable prefixes and interrupted recovery passed")
    }

    // Write a once-only interrupted image for an independent OpenZFS
    // import. Keep the five blocks following the gap on disk, including
    // their valid checksums. No previously written block is changed.
    private static func interruption(_ disk: Disk, torn: Bool) {
        let trial = Trial(disk)
        var pool = trial.open()!
        let original = pool.info(path.utf8Span.span, read: trial.read)!
        let bytes = Array(pattern().prefix(16 * ZFS.maxWriteSize))
        precondition(pool.write(original, offset: 0, from: bytes.span,
                                read: trial.read, write: trial.write, flush: trial.flush))
        precondition(trial.changes.map { $0.data.count } == [4096, 65536, 65536])
        let start = 2 * 8192 + (torn ? 4096 : 0)
        for i in start..<(3 * 8192) { trial.changes[2].data[i] = 0 }
        for (sector, data) in trial.changes {
            precondition(disk.write(sector, from: data.span) && disk.flush())
        }
        precondition(disk.open() == nil)
    }

    private static func large(_ disk: Disk) {
        var pool = disk.open()!
        print("ZFS intent log capacity", pool.transactionCapacity)
        let file = pool.create(bulk.utf8Span.span, mode: 0o644, uid: 0, gid: 0,
                               read: disk.read, write: disk.write, flush: disk.flush)!
        let chunk = pattern()
        let barriers = disk.flushes
        for offset in stride(from: 0, to: size, by: chunk.count) {
            precondition(pool.writeSome(file, offset: UInt64(offset), from: chunk.span,
                                        read: disk.read, write: disk.write, flush: disk.flush) == chunk.count)
        }
        precondition(pool.info(bulk.utf8Span.span, read: disk.read)?.size == UInt64(size))
        precondition(pool.pendingTransactions > 32768)
        // 17 records per 128 KiB write, with at most one extra request
        // per region if the group must be split at a boundary.
        let calls = size / chunk.count
        precondition(disk.submissions == disk.flushes &&
                     disk.flushes - barriers <= calls * 3 + pool.pendingTransactions / 2048)
        print("ZFS catalogue flushes", disk.flushes - barriers)
        precondition(zip(disk.written.dropFirst(), disk.written.dropFirst(2)).contains { $1 != $0 + 16 })
        let before = disk.written.count
        precondition(!pool.write(file, offset: UInt64(Int64.max) - UInt64(chunk.count - 1), from: chunk.span,
                                 read: disk.read, write: disk.write, flush: disk.flush))
        precondition(disk.written.count == before)
    }

    // Exclude the head from the record count. Metadata and random
    // reads resolving names are included in the request budget.
    private static func verifyReplay(_ disk: Disk) {
        let records = disk.written.count - 1
        let before = disk.reads, batches = disk.batchReads
        let pool = disk.open()!
        precondition(pool.writable && pool.pendingTransactions == records)
        let requests = disk.reads - before
        precondition(requests <= (records + 7) / 8 + 128)
        precondition(disk.batchReads - batches >= records / 8 - 1)
        print("ZFS replay", records, "records in", requests, "reads")

        // Faults in the middle of a batch, across a 16 MiB boundary,
        // and at the end of a long chain must still stop recovery.
        disk.lost = disk.written[13] + 3
        precondition(disk.open() == nil)
        disk.lost = nil
        for index in [13, 2048, 2049, records - 1] {
            disk.corrupt = disk.written[index] + 4
            precondition(disk.open() == nil)
            disk.corrupt = nil
            disk.blank = disk.written[index]
            precondition(disk.open() == nil)
            disk.blank = nil
        }
    }

    private static func verifyLarge(_ disk: Disk, _ pool: ZFS) {
        let chunk = pattern()
        let two = chunk + chunk
        for offset in [0, ZFS.maxWriteSize - 1, 65533, 131071, 134217725, size - 8192] {
            let start = offset % chunk.count
            let calls = disk.reads
            precondition(disk.contents(bulk, pool, offset: UInt64(offset)) == Array(two[start..<(start + 8192)]))
            if pool.pendingTransactions > 32768 { precondition(disk.reads - calls <= 8) }
        }
    }

    private static let alias = "/root/dir/alias"
    private static let target = "../created.txt"
    private static let longTarget = String(repeating: "x", count: 1023)
    private static let stamp = "/root/timestamps"

    private static func timestamps(_ disk: Disk) {
        var pool = disk.open()!
        let name = stamp.utf8Span.span
        let file = pool.create(name, mode: 0o600, uid: 0, gid: 0, read: disk.read,
                               write: disk.write, flush: disk.flush)!
        let before = disk.written.count
        precondition(pool.setTimes(name, access: nil, modified: nil, read: disk.read,
                                   write: disk.write, flush: disk.flush)?.object == file.object)
        precondition(pool.setTimes(name, access: (1, 1_000_000_000), modified: nil,
                                   read: disk.read, write: disk.write, flush: disk.flush) == nil)
        precondition(pool.setTimes(name, access: nil, modified: (1, .max),
                                   read: disk.read, write: disk.write, flush: disk.flush) == nil)
        precondition(pool.setTimes("/root/protected".utf8Span.span, access: nil, modified: (1, 2),
                                   read: disk.read, write: disk.write, flush: disk.flush) == nil)
        precondition(disk.written.count == before)

        let both = pool.setTimes(name, access: (0, 0), modified: (12, 34),
                                 read: disk.read, write: disk.write, flush: disk.flush)!
        precondition((both.atime, both.atimeNanos) == (0, 0) && (both.mtime, both.mtimeNanos) == (12, 34))
        let partial = pool.setTimes(name, access: (1_600_000_000, 999_999_999), modified: nil,
                                    read: disk.read, write: disk.write, flush: disk.flush)!
        precondition((partial.mtime, partial.mtimeNanos) == (12, 34))
        precondition(pool.setattr(name, mode: 0o640, uid: 38, gid: 44,
                                  read: disk.read, write: disk.write, flush: disk.flush) != nil)
        let final = pool.setTimes(name, access: nil, modified: (1_700_000_000, 123_456_789),
                                  read: disk.read, write: disk.write, flush: disk.flush)!
        precondition((final.atime, final.atimeNanos) == (1_600_000_000, 999_999_999))
        precondition(final.mode == 0o100640 && final.uid == 38 && final.gid == 44)
        for other in [path, "/root/dir", alias] {
            precondition(pool.setTimes(other.utf8Span.span, access: nil, modified: (1_650_000_000, 987_654_321),
                                       read: disk.read, write: disk.write, flush: disk.flush) != nil)
        }
    }

    private static func verifyTimes(_ disk: Disk, _ original: ZFS) {
        var pool = original
        let file = pool.info(stamp.utf8Span.span, read: disk.read)!
        precondition(file.mode == 0o100640 && file.uid == 38 && file.gid == 44)
        precondition((file.atime, file.atimeNanos) == (1_600_000_000, 999_999_999))
        precondition((file.mtime, file.mtimeNanos) == (1_700_000_000, 123_456_789))
        for other in [path, "/root/dir", alias] {
            let entry = pool.info(other.utf8Span.span, read: disk.read)!
            precondition((entry.mtime, entry.mtimeNanos) == (1_650_000_000, 987_654_321))
        }
    }

    private static func links(_ disk: Disk) {
        var pool = disk.open()!
        let temp = "/root/dir/intermediate".utf8Span.span
        let initial = disk.written.count
        for bad in ["", "x\0y", String(repeating: "a", count: 1024)] {
            precondition(pool.symlink(temp, target: bad.utf8Span.span, uid: 0, gid: 0,
                                      read: disk.read, write: disk.write, flush: disk.flush) == nil)
        }
        precondition(pool.setattr("/root/protected".utf8Span.span, mode: 0o644, uid: 0, gid: 0,
                                  read: disk.read, write: disk.write, flush: disk.flush) == nil)
        precondition(pool.setattr(path.utf8Span.span, mode: 0o4644, uid: 0, gid: 0,
                                  read: disk.read, write: disk.write, flush: disk.flush) == nil)
        precondition(disk.written.count == initial)
        precondition(pool.symlink("/root/long".utf8Span.span, target: longTarget.utf8Span.span,
                                  uid: 0, gid: 0, read: disk.read, write: disk.write, flush: disk.flush) != nil)
        for i in 0...1 {
            let link = pool.symlink(temp, target: target.utf8Span.span, uid: 0, gid: 0,
                                    read: disk.read, write: disk.write, flush: disk.flush)!
            precondition(link.symlink && Int(link.size) == target.utf8.count)
            if i == 0 {
                precondition(pool.unlink(temp, read: disk.read, write: disk.write, flush: disk.flush))
            } else {
                precondition(pool.rename(temp, to: alias.utf8Span.span, read: disk.read,
                                         write: disk.write, flush: disk.flush))
            }
        }
        precondition(pool.setattr("/root/dir".utf8Span.span, mode: 0o1770, uid: 0, gid: 8,
                                  read: disk.read, write: disk.write, flush: disk.flush)?.mode == 0o041770)
        for mode: UInt64 in [0o600, 0o750] {
            let attrs = pool.setattr(path.utf8Span.span, mode: mode, uid: 38, gid: 44,
                                     read: disk.read, write: disk.write, flush: disk.flush)!
            precondition(attrs.mode == (0o100000 | mode) && attrs.uid == 38 && attrs.gid == 44)
        }
        precondition(pool.setattr("/root/dir/file".utf8Span.span, mode: 0o640, uid: 11, gid: 22,
                                  read: disk.read, write: disk.write, flush: disk.flush) != nil)
    }

    private static func verifyLinks(_ disk: Disk, _ original: ZFS) {
        var pool = original
        let link = pool.info(alias.utf8Span.span, read: disk.read)!
        precondition(link.symlink && Int(link.size) == target.utf8.count)
        var contents = [UInt8](repeating: 0, count: 1024)
        var bytes = contents.mutableSpan
        precondition(pool.readLink(link, into: &bytes, read: disk.read) == target.utf8.count)
        precondition(bytes.span.extracting(0..<target.utf8.count).zfsEquals(target.utf8Span.span))
        let long = pool.info("/root/long".utf8Span.span, read: disk.read)!
        precondition(long.symlink && long.size == 1023)
        precondition(pool.readLink(long, into: &bytes, read: disk.read) == 1023)
        precondition(bytes.span.extracting(0..<1023).zfsEquals(longTarget.utf8Span.span))
        var short = bytes._mutatingExtracting(0..<7)
        precondition(pool.readLink(long, into: &short, read: disk.read) == 7)
        precondition(short.span.zfsEquals("xxxxxxx".utf8Span.span))
        let dir = pool.info("/root/dir".utf8Span.span, read: disk.read)!
        precondition(dir.mode == 0o041770 && dir.uid == 0 && dir.gid == 8 && dir.size == 4)
        let attrs = pool.info(path.utf8Span.span, read: disk.read)!
        precondition(attrs.mode == 0o100750 && attrs.uid == 38 && attrs.gid == 44)
        let file = pool.info("/root/dir/file".utf8Span.span, read: disk.read)!
        precondition(file.mode == 0o100640 && file.uid == 11 && file.gid == 22)
    }

    private static let source = "/root/hard"
    private static let destination = "/root/linked"
    private static func hardLinks(_ disk: Disk) {
        var pool = disk.open()!
        let scratch = "/root/scratch".utf8Span.span
        let file = pool.create(scratch, mode: 0o600, uid: 0, gid: 0,
                               read: disk.read, write: disk.write, flush: disk.flush)!
        precondition(pool.write(file, offset: 0, from: "original".utf8Span.span, read: disk.read,
                                write: disk.write, flush: disk.flush))
        let temp = "/root/another".utf8Span.span
        let name = source.utf8Span.span
        let final = destination.utf8Span.span
        precondition(!pool.link("/root/dir".utf8Span.span, to: temp, read: disk.read,
                                write: disk.write, flush: disk.flush))
        precondition(!pool.link(scratch, to: scratch, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.link(scratch, to: temp, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.link(scratch, to: name, read: disk.read, write: disk.write, flush: disk.flush))
        pool = disk.open()!
        precondition(pool.info(name, read: disk.read)?.links == 3)
        precondition(pool.truncate(file, size: 0, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.write(file, offset: 0, from: "linked".utf8Span.span, read: disk.read,
                                write: disk.write, flush: disk.flush))
        precondition(disk.contents(source, pool) == Array("linked".utf8))
        precondition(pool.unlink(scratch, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.rename(temp, to: final, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.link(path.utf8Span.span, to: temp, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.rename(final, to: temp, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.rename(temp, to: final, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.info(path.utf8Span.span, read: disk.read)?.links == 1)
    }

    private static func committedAliases(_ disk: Disk, _ pool: inout ZFS) {
        let name = source.utf8Span.span
        let alias = "/root/temporary-alias".utf8Span.span
        let file = pool.info(name, read: disk.read)!
        let bytes = "update".utf8Span.span
        let count = disk.written.count
        // A committed hard link may refer to a pinned executable. Without
        // explicit verification by the VFS all mutations must fail.
        precondition(!pool.link(name, to: alias, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.truncate(file, size: 0, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.writeSome(file, offset: 0, from: bytes, read: disk.read,
                                    write: disk.write, flush: disk.flush) == nil)
        precondition(pool.setattr(name, mode: 0o640, uid: 0, gid: 0, read: disk.read,
                                  write: disk.write, flush: disk.flush) == nil)
        precondition(pool.setTimes(name, access: nil, modified: (10, 20), read: disk.read,
                                   write: disk.write, flush: disk.flush) == nil)
        precondition(disk.written.count == count)
        precondition(pool.link(name, to: alias, read: disk.read, write: disk.write, flush: disk.flush,
                               aliasesVerified: true))
        precondition(pool.truncate(file, size: 0, read: disk.read, write: disk.write, flush: disk.flush,
                                   aliasesVerified: true))
        precondition(pool.writeSome(file, offset: 0, from: bytes, read: disk.read, write: disk.write,
                                    flush: disk.flush, aliasesVerified: true) == bytes.count)
        precondition(disk.contents(destination, pool) == Array("update".utf8))
        precondition(pool.setattr(alias, mode: 0o640, uid: 0, gid: 0, read: disk.read,
                                  write: disk.write, flush: disk.flush, aliasesVerified: true) != nil)
        precondition(pool.info(name, read: disk.read)?.mode == 0o100640)
        precondition(pool.setTimes(alias, access: nil, modified: (10, 20), read: disk.read,
                                   write: disk.write, flush: disk.flush, aliasesVerified: true) != nil)
        precondition(pool.info(name, read: disk.read)?.mtimeNanos == 20)
        precondition(pool.unlink(alias, read: disk.read, write: disk.write, flush: disk.flush))
    }

    private static func verifyHardLinks(_ disk: Disk, _ original: ZFS) {
        var pool = original
        let file = pool.info(source.utf8Span.span, read: disk.read)!
        let alias = pool.info(destination.utf8Span.span, read: disk.read)!
        precondition(file.links == 2 && alias.links == 2 && alias.object == file.object)
        let initial = CommandLine.arguments[1] == "write"
        let expected = Array((initial ? "linked" : "update").utf8)
        precondition(disk.contents(source, pool) == expected)
        precondition(disk.contents(destination, pool) == expected)
        if !initial { precondition(alias.mode == 0o100640 && (alias.mtime, alias.mtimeNanos) == (10, 20)) }
        var count = 0
        precondition(pool.visit(in: "/root".utf8Span.span, read: disk.read) { name, attrs in
            if attrs.object == file.object {
                precondition(name.zfsEquals("linked".utf8Span.span) || name.zfsEquals("hard".utf8Span.span))
                count += 1
            }
            return true
        })
        precondition(count == 2)
    }

    private static func moveTree(_ disk: Disk) {
        var pool = disk.open()!
        let old = "/root/static".utf8Span.span
        let next = "/root/envelope/static".utf8Span.span
        let child = "/root/tree".utf8Span.span
        let target = "/root/envelope/child".utf8Span.span
        for name in ["/root/envelope", "/root/envelope/child", "/root/tree"] {
            precondition(pool.mkdir(name.utf8Span.span, mode: 0o755, uid: 0, gid: 0,
                                    read: disk.read, write: disk.write, flush: disk.flush) != nil)
        }
        let from = "/root/cross".utf8Span.span
        let file = pool.create(from, mode: 0o600, uid: 0, gid: 0,
                               read: disk.read, write: disk.write, flush: disk.flush)!
        precondition(pool.write(file, offset: 0, from: "moved".utf8Span.span,
                                read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.rename(from, to: "/root/tree/leaf".utf8Span.span, read: disk.read,
                                 write: disk.write, flush: disk.flush))
        let count = disk.written.count
        precondition(!pool.rename(old, to: child, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.rename(child, to: "/root/tree/loop".utf8Span.span,
                                  read: disk.read, write: disk.write, flush: disk.flush))
        precondition(!pool.rename(child, to: "/root/dir/file".utf8Span.span,
                                  read: disk.read, write: disk.write, flush: disk.flush))
        precondition(disk.written.count == count)
        precondition(pool.rename(old, to: next, read: disk.read, write: disk.write, flush: disk.flush))
        pool = disk.open()!
        precondition(pool.rename(child, to: target, read: disk.read, write: disk.write, flush: disk.flush))
    }

    private static func verifyTree(_ disk: Disk, _ original: ZFS) {
        var pool = original
        precondition(pool.info("/root/static".utf8Span.span, read: disk.read) == nil)
        precondition(pool.info("/root/tree".utf8Span.span, read: disk.read) == nil)
        precondition(pool.info("/root/cross".utf8Span.span, read: disk.read) == nil)
        let dir = pool.info("/root/envelope".utf8Span.span, read: disk.read)!
        precondition(dir.directory && dir.size == 4 && dir.links == 4)
        precondition(disk.contents("/root/envelope/static/inner", pool) == Array("static\n".utf8))
        precondition(disk.contents("/root/envelope/child/leaf", pool) == Array("moved".utf8))
        var visits = 0
        precondition(pool.visit(in: "/root/envelope".utf8Span.span, read: disk.read) { _, file in
            precondition(file.directory && file.links == 2 && file.size == 3)
            visits += 1
            return true
        })
        precondition(visits == 2)
    }

    // Bytewise ZAP names and intent keys must preserve both canonical
    // forms. Compare raw bytes even in the test since Swift Strings
    // consider the first two names equal.
    private static let folder = "/root/資料"
    private static let names = ["café", "cafe\u{301}", "CAFÉ", String(repeating: "界", count: 85)]
    private static func unicodeNames(_ disk: Disk) {
        var pool = disk.open()!
        let seed = "/root/源".utf8Span.span
        let count = disk.written.count
        let invalid: [[UInt8]] = [[0x80], [0xc0, 0xaf], [0xe2, 0x82], [0xed, 0xa0, 0x80],
                                  [0xf4, 0x90, 0x80, 0x80], Array(names[3].utf8) + [0x61]]
        for suffix in invalid {
            let path = Array("/root/".utf8) + suffix
            precondition(pool.create(path.span, mode: 0o644, uid: 0, gid: 0,
                                     read: disk.read, write: disk.write, flush: disk.flush) == nil)
            precondition(!pool.link(seed, to: path.span, read: disk.read, write: disk.write, flush: disk.flush))
            precondition(!pool.rename(seed, to: path.span, read: disk.read, write: disk.write, flush: disk.flush))
        }
        precondition(pool.writable && disk.written.count == count)
        precondition(pool.mkdir(folder.utf8Span.span, mode: 0o755, uid: 0, gid: 0,
                                read: disk.read, write: disk.write, flush: disk.flush) != nil)
        for name in names {
            let path = folder + "/" + name
            let file = pool.create(path.utf8Span.span, mode: 0o644, uid: 0, gid: 0, read: disk.read,
                                   write: disk.write, flush: disk.flush)!
            precondition(pool.write(file, offset: 0, from: name.utf8Span.span, read: disk.read,
                                    write: disk.write, flush: disk.flush))
        }
        let moved = "/root/資料/移動".utf8Span.span
        precondition(pool.rename(seed, to: moved, read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.link(moved, to: "/root/資料/📚".utf8Span.span,
                               read: disk.read, write: disk.write, flush: disk.flush))
        precondition(pool.symlink("/root/資料/参照".utf8Span.span, target: "移動".utf8Span.span,
                                  uid: 0, gid: 0, read: disk.read, write: disk.write, flush: disk.flush) != nil)
    }

    private static func verifyUnicode(_ disk: Disk, _ original: ZFS) {
        var pool = original
        precondition(pool.info("/root/源".utf8Span.span, read: disk.read) == nil)
        let moved = pool.info("/root/資料/移動".utf8Span.span, read: disk.read)!
        let alias = pool.info("/root/資料/📚".utf8Span.span, read: disk.read)!
        precondition(moved.links == 2 && moved.object == alias.object)
        precondition(disk.contents("/root/資料/📚", pool) == Array("seed\n".utf8))
        for name in names {
            precondition(disk.contents(folder + "/" + name, pool) == Array(name.utf8))
        }
        var entries = Set((names + ["移動", "📚", "参照"]).map { Array($0.utf8) })
        precondition(pool.visit(in: folder.utf8Span.span, read: disk.read) { name, _ in
            precondition(entries.remove((0..<name.count).map { name[$0] }) != nil)
            return true
        })
        precondition(entries.isEmpty)
    }

    // Reconstruct overlapping writes across 64-byte bitmap words,
    // 64 KiB index buckets and the final bytes of the caller's span.
    // Compare against a byte model both before and after stock replay.
    private static func overlaps(_ disk: Disk, write: Bool) {
        var pool = disk.open()!
        let name = "/root/overlap".utf8Span.span
        if write {
            precondition(pool.create(name, mode: 0o600, uid: 0, gid: 0, read: disk.read,
                                     write: disk.write, flush: disk.flush) != nil)
        }
        let file = pool.info(name, read: disk.read)!
        var expected = pattern()
        if write {
            precondition(pool.write(file, offset: 0, from: expected.span, read: disk.read,
                                    write: disk.write, flush: disk.flush))
            precondition(pool.truncate(file, size: 65523, read: disk.read, write: disk.write, flush: disk.flush))
        }
        for i in 65523..<expected.count { expected[i] = 0 }
        for (i, offset) in [131071, 65535, 5, 64, 65465, 129, 63, 31, 65536, 65470, 6].enumerated() {
            let length = [1, 7816, 5322, 64, 513, 65, 201, 17, 171, 33, 1][i]
            let data = [UInt8](repeating: UInt8(220 + i), count: length)
            if write {
                precondition(pool.write(file, offset: UInt64(offset), from: data.span, read: disk.read,
                                        write: disk.write, flush: disk.flush))
            }
            expected.replaceSubrange(offset..<(offset + length), with: data)
        }
        if write { pool = disk.open()! }
        for offset in [0, 1, 7, 63, 64, 65457, 65535, 65536, 131071] {
            let size = expected.count - offset
            var output = [UInt8](repeating: 0xfe, count: size + 14)
            var bytes = output.mutableSpan._consumingExtracting(7..<(size + 14))
            precondition(pool.read(file, offset: UInt64(offset), into: &bytes, read: disk.read) == size)
            precondition(output[7..<(size + 7)].elementsEqual(expected.dropFirst(offset)))
            precondition(output.prefix(7).allSatisfy { $0 == 0xfe } && output.suffix(7).allSatisfy { $0 == 0xfe })
        }
    }

    static func main() throws {
        let disk = try Disk()
        switch CommandLine.arguments[1] {
        case "gap", "torn":
            interruption(disk, torn: CommandLine.arguments[1] == "torn")
            return
        case "batch": batches(disk); return
        case "write":
            // Same geometry and no bootfs on any of the control pools.
            // utf8only by itself leaves names bytewise comparable.
            let supported = try Disk("utf8only.img")
            precondition(supported.open() != nil)
            for name in ["normalized.img", "insensitive.img"] {
                let unsupported = try Disk(name)
                precondition(unsupported.open() == nil)
            }
            batches(disk)
            change(disk)
            move(disk)
            links(disk)
            hardLinks(disk)
            moveTree(disk)
            unicodeNames(disk)
            timestamps(disk)
            large(disk)
            verifyReplay(disk)
        case "retire":
            // OpenZFS replay advanced the TXG, retired the original chain
            // and allocated another blank head. Verify a second chain.
            var pool = disk.open()!
            precondition(pool.writable && pool.remainingTransactions > 0 && pool.pendingTransactions == 0)
            let entry = pool.create("/root/generation".utf8Span.span, mode: 0o644, uid: 0, gid: 0,
                                    read: disk.read, write: disk.write, flush: disk.flush)!
            precondition(pool.write(entry, offset: 0, from: "next".utf8Span.span,
                                    read: disk.read, write: disk.write, flush: disk.flush))
            precondition(pool.remainingTransactions == pool.transactionCapacity - 2)
            committedAliases(disk, &pool)
        case "verify": break
        default: preconditionFailure()
        }
        overlaps(disk, write: CommandLine.arguments[1] == "write")
        let pool = disk.open()!
        if CommandLine.arguments[1] != "write" {
            precondition(disk.contents("/root/generation", pool) == Array("next".utf8))
        }
        precondition(disk.contents("/root/first", pool) == nil)
        precondition(disk.contents("/root/second", pool) == Array("staged".utf8))
        precondition(disk.contents("/root/third", pool) == Array("first\n".utf8))
        precondition(disk.contents("/root/dir/file", pool) == Array("replacement".utf8))
        precondition(disk.contents("/root/obsolete", pool) == nil)
        precondition(disk.contents(newPath, pool) == Array("SwiftBSD created twice\n".utf8))
        precondition(disk.contents(newPath, pool, offset: 15) == Array("d twice\n".utf8))
        precondition(disk.contents(path, pool) == Array("SwiftBSD ZFS\n".utf8))
        for i in 0..<40 {
            let path = "/root/name-\(i)"
            precondition(disk.contents(path, pool) == Array(path.utf8))
        }
        verifyLinks(disk, pool)
        verifyTimes(disk, pool)
        verifyHardLinks(disk, pool)
        verifyTree(disk, pool)
        verifyUnicode(disk, pool)
        verifyLarge(disk, pool)
        print("Swift ZFS contents verified, txg", pool.txg)
    }
}
