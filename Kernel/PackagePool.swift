#if PACKAGES && XFCE
// The VM and ELF loader borrow contiguous spans. Give each live file a
// contiguous run in the desktop payload window, keeping its logical inode
// stable when an unpinned run moves. No guest address is stored on disk.
struct PackagePool {
    struct Block {
        var owner: UInt32 = 0   // zero means free, disk indices start at 32
        var banks: UInt8 = 0
        var length: UInt32 = 0
        var checksum: UInt32 = 0
    }
    var blocks = InlineArray<11776, Block>(repeating: Block())

    static func count(_ bytes: Int) -> Int {
        (bytes + DataVolume.slotBytes - 1) / DataVolume.slotBytes
    }

    mutating func claim(_ index: Int, _ range: Range<Int>) {
        for i in range {
            precondition(blocks[i].owner == 0)
            blocks[i] = Block(owner: UInt32(index))
        }
    }

    mutating func release(_ index: Int, _ range: Range<Int>) {
        for i in range {
            precondition(blocks[i].owner == index)
            blocks[i] = Block()
        }
    }

    // Calls during metadata-only changes leave cached payloads intact.
    // A short final block also checks its byte count on each commit.
    mutating func invalidate(_ first: Int, _ range: Range<Int>) {
        if range.isEmpty { return }
        for i in (first + range.lowerBound / DataVolume.slotBytes)..<(first + Self.count(range.upperBound)) {
            blocks[i].banks = 0
        }
    }

    private mutating func move(_ index: Int, to destination: Int,
                               _ files: inout DataVolume.Files, _ bytes: borrowing PackagePayload) {
        let start = files[index].extent
        if destination == start { return }
        let size = files[index].size
        let n = Self.count(size)
        release(index, start..<(start + n))
        claim(index, destination..<(destination + n))
        bytes.move(start, to: destination, size: size)
        files[index].extent = destination
    }

    // Move neighbours towards opposite edges only when no free interval
    // is large enough. Mapped files form fixed boundaries. Walking in
    // physical order avoids overwriting any unread neighbour.
    private mutating func compact(around index: Int, _ files: inout DataVolume.Files,
                                  _ bytes: borrowing PackagePayload) {
        let left = Self.count(files[index].size) == 0 ? DataVolume.cacheBlocks : files[index].extent
        var cursor = 0, next = 0
        while cursor < left {
            let i = Int(blocks[cursor].owner)
            if i == 0 { cursor += 1; continue }
            let n = Self.count(files[i].size)
            precondition(n > 0 && cursor == files[i].extent)
            if files[i].pinned(i) { next = cursor }
            else { move(i, to: next, &files, bytes) }
            cursor += n
            next += n
        }
        let right = left + Self.count(files[index].size)
        cursor = DataVolume.cacheBlocks
        next = cursor
        while cursor > right {
            let i = Int(blocks[cursor - 1].owner)
            if i == 0 { cursor -= 1; continue }
            let n = Self.count(files[i].size)
            precondition(n > 0 && cursor - n == files[i].extent)
            if files[i].pinned(i) { next = cursor }
            else { move(i, to: next - n, &files, bytes) }
            cursor -= n
            next -= n
        }
    }

    private func find(_ count: Int, for index: Int, growing: Bool) -> Int? {
        var run = 0
        var largest = 0, start = 0
        let entries = blocks.span
        for i in 0..<DataVolume.cacheBlocks {
            if entries[i].owner != 0 && entries[i].owner != index {
                run = 0
                continue
            }
            run += 1
            if !growing && run == count { return i + 1 - run }
            if run > largest { largest = run; start = i + 1 - run }
        }
        // When two files grow alternately (database and journal) leave
        // space on both sides. Do not reserve or charge the unused gap.
        return largest < count ? nil : start + (largest - count) / 2
    }

    mutating func resize(_ index: Int, _ size: Int, _ files: inout DataVolume.Files,
                         _ bytes: borrowing PackagePayload) -> UInt64? {
        let first = files[index].extent
        let old = Self.count(files[index].size)
        let count = Self.count(size)
        if count == old { return nil }
        if count < old {
            release(index, (first + count)..<(first + old))
            if count == 0 { files[index].extent = 0 }
            return nil
        }
        // Appends normally inspect only the additional blocks.
        if first + count <= DataVolume.cacheBlocks {
            let tail = (first + old)..<(first + count)
            var available = true
            for i in tail where blocks[i].owner != 0 { available = false; break }
            if available {
                claim(index, tail)
                return nil
            }
        }
        if files[index].pinned(index) { return 16 }
        var destination = find(count, for: index, growing: old != 0)
        if destination == nil {
            // Unlinked descriptors keep their data through close and the
            // final unmap. Collect them before reporting a full volume.
            for i in DataVolume.slots where !DataVolume.expanded && i != index && files[i].size != 0 && files[i].reusable(i) {
                release(i, files[i].run)
                files[i].extent = 0
                files[i].size = 0
            }
            var available = old
            for i in 0..<DataVolume.cacheBlocks where blocks[i].owner == 0 { available += 1 }
            guard available >= count else { return 28 }
            compact(around: index, &files, bytes)
            destination = find(count, for: index, growing: old != 0)
        }
        guard let destination else { return 28 }
        move(index, to: destination, &files, bytes)
        claim(index, (destination + old)..<(destination + count))
        return nil
    }
}
#endif

#if PACKAGES && XFCE
// Physical disk locations are independent of the VM's contiguous file cache.
// Each location identifies a run in the last fully committed bank. The next
// bank can reuse its copy only while its address, length and bytes still match.
struct PackageStore {
    struct Place {
        var first: UInt32 = 0
        var count: UInt32 = 0
        var crc: UInt32 = 0
        var planned: UInt32 = 0
        var mirrored = false
    }
    var saved = InlineArray<131072, Place>(repeating: Place())
    var used = 0

    struct Space {
        private var bits = InlineArray<8192, UInt64>(repeating: 0)
        private var cursor = 0

        mutating func take(_ first: Int, _ count: Int, _ limit: Int) -> Bool {
            guard first >= 0, count <= limit - first else { return false }
            for i in first..<(first + count) where bits[i >> 6] & (1 << (i & 63)) != 0 { return false }
            for i in first..<(first + count) { bits[i >> 6] |= 1 << (i & 63) }
            return true
        }

        mutating func allocate(_ count: Int, _ limit: Int) -> Int? {
            var run = 0
            while cursor < limit {
                let taken = bits[cursor >> 6] & (1 << (cursor & 63)) != 0
                cursor += 1
                run = taken ? 0 : run + 1
                if run == count { return cursor - count }
            }
            return nil
        }
    }

    mutating func plan(_ files: DataVolume.FileView, _ active: Range<Int>, _ limit: Int) -> Bool {
        // Keep existing offsets stable so a SQLite transaction cannot force
        // all installed files to move. A compact rewrite to the inactive
        // bank is always possible when the sum of live allocations fits.
        var space = Space()
        for i in active where files[i].name.count > 0 && files[i].size != 0 {
            let n = PackagePool.count(files[i].size)
            let start = saved[i].first
            saved[i].planned = saved[i].count >= n && space.take(Int(start), n, limit) ? start : .max
        }
        for i in active where files[i].name.count > 0 && files[i].size != 0 && saved[i].planned == .max {
            let n = PackagePool.count(files[i].size)
            guard let start = space.allocate(n, limit) else {
                var pos = 0
                for j in active where files[j].name.count > 0 {
                    saved[j].planned = UInt32(pos)
                    pos += PackagePool.count(files[j].size)
                }
                return pos <= limit
            }
            saved[i].planned = UInt32(start)
        }
        return true
    }
}
#endif
