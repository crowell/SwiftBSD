#if PACKAGES && XFCE
// The VM and ELF loader borrow contiguous spans. Give each live file a
// contiguous run in the desktop payload window, keeping its logical inode
// stable when a run moves. No guest address is stored on disk.
struct PackagePool {
    struct Block {
        // Slot zero is a valid temporary inode. Keep four bytes of
        // bookkeeping per owner and reserve zero for an unused block.
        var slot: UInt32 = 0
        var owner: Int? { slot == 0 ? nil : Int(slot) - 1 }
        var banks: UInt8 = 0
        // One bit per 4 KiB page in a native desktop cache block.
        var dirtyPages: UInt16 = 0
        var length: UInt32 = 0
        var checksum: UInt32 = 0
    }
    var blocks = InlineArray<11776, Block>(repeating: Block())
    // Only disk-backed inodes contribute to vfs.bufspace. Moving a
    // resident run changes its address but never its charge.
    private(set) var bufferBytes: UInt64 = 0

    static func count(_ bytes: Int) -> Int {
        (bytes + DataVolume.slotBytes - 1) / DataVolume.slotBytes
    }

    mutating func claim(_ index: Int, _ range: Range<Int>) {
        if DataVolume.slots.contains(index) { bufferBytes += UInt64(range.count * DataVolume.slotBytes) }
        for i in range {
            precondition(blocks[i].owner == nil)
            blocks[i] = Block(slot: UInt32(index + 1), dirtyPages: .max)
        }
    }

    mutating func release(_ index: Int, _ range: Range<Int>) {
        if DataVolume.slots.contains(index) { bufferBytes -= UInt64(range.count * DataVolume.slotBytes) }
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
            let base = (i - first) * DataVolume.slotBytes
            let low = max(0, range.lowerBound - base) / 4096
            let high = (min(DataVolume.slotBytes, range.upperBound - base) - 1) / 4096
            blocks[i].dirtyPages |= (UInt16.max << low) & (UInt16.max >> (15 - high))
        }
    }

    // Moving the cache does not invalidate native disk data. Preserve
    // the exact dirty pages even for overlapping compaction moves.
    mutating func relocate(_ owner: Int, from start: Int, to destination: Int, count: Int) {
        guard start != destination else { return }
        for n in 0..<count {
            let step = start < destination ? count - 1 - n : n
            let src = start + step, dst = destination + step
            precondition(blocks[src].owner == owner && blocks[dst].owner == nil)
            blocks[dst] = blocks[src]
            blocks[src] = Block()
        }
    }

    func dirty(_ page: Int) -> Bool {
        blocks[page / 16].dirtyPages & (UInt16(1) << (page % 16)) != 0
    }

    private mutating func move(_ index: Int, to destination: Int,
                               _ files: inout DataVolume.Files, _ bytes: borrowing PackagePayload) {
        let start = files[index].extent
        if destination == start { return }
        let size = files[index].size
        let n = Self.count(size)
        #if hasFeature(Embedded)
        if n != 0 && files[index].pinned(index) { UserSpace.quiesceFileViews(from: start, blocks: n) }
        #endif
        #if NATIVE_DISK
        if NativeDesktop.active {
            relocate(index, from: start, to: destination, count: n)
        } else {
            release(index, start..<(start + n))
            claim(index, destination..<(destination + n))
        }
        #else
        release(index, start..<(start + n))
        claim(index, destination..<(destination + n))
        #endif
        // Retain a mapped partial page's zero tail too. No guest task
        // can run between the memmove and the page table update.
        let mapped = files[index].pinned(index)
        bytes.move(start, to: destination, size: mapped ? (size + 4095) & ~4095 : size)
        // A closed mapping can still have pending writes at the old
        // block address. Keep these attached to the inode during compaction.
        if n != 0 && (mapped || DataVolume.slots.contains(index)) {
            UserSpace.moveFileViews(from: start, to: destination, blocks: n)
        }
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
            guard let i = blocks[cursor].owner else { cursor += 1; continue }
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
            guard let i = blocks[cursor - 1].owner else { cursor -= 1; continue }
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
            if entries[i].owner != nil && entries[i].owner != index {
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

    mutating func discardTemporary(_ index: Int, _ files: inout DataVolume.Files) {
        guard files[index].largeTemporary else { return }
        precondition(!DataVolume.slots.contains(index))
        release(index, files[index].run)
        files[index].extent = 0
        files[index].size = 0
        files[index].largeTemporary = false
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
            for i in tail where blocks[i].owner != nil { available = false; break }
            if available {
                claim(index, tail)
                return nil
            }
        }
        // A database can extend an actively mapped WAL index even
        // when the block after its old run has already been allocated.
        var destination = find(count, for: index, growing: old != 0)
        if destination == nil {
            // Unlinked descriptors keep their data through close and the
            // final unmap. Collect them before reporting a full volume.
            for i in DataVolume.slots where !DataVolume.expanded && i != index && files[i].size != 0 && files[i].reusable(i) {
                release(i, files[i].run)
                files[i].extent = 0
                files[i].size = 0
            }
            // A temporary file may outlive its last name and descriptor
            // through a mapping. Reap only after the final unmap.
            for n in 0..<(DataVolume.fileCount - DataVolume.slots.count) {
                let i = n < DataVolume.firstSlot ? n : n + DataVolume.slots.count
                if i != index && files[i].largeTemporary && files[i].reusable(i) {
                    discardTemporary(i, &files)
                }
            }
            var available = old
            for i in 0..<DataVolume.cacheBlocks where blocks[i].owner == nil { available += 1 }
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
    #if hasFeature(Embedded)
    var saved = InlineArray<131072, Place>(repeating: Place())
    #else
    // The host test constructs additional cold drivers on the same stack.
    var saved = [Place](repeating: Place(), count: 131072)
    #endif
    var used = 0

    // One writer owns a growing prefix of the older bank until the next
    // durability barrier. Switching large writers first seals that bank.
    // Small cached writes can continue in parallel without any extra I/O.
    var staged: Int?
    var overwritten = 0
    #if hasFeature(Embedded)
    var sums = InlineArray<524288, UInt32>(repeating: 0)
    #else
    var sums = [UInt32](repeating: 0, count: 524288)
    #endif

    // Open, unlinked cold files still need a copy across a bank switch.
    // Their private ranges never appear in a published directory.
    static func live(_ file: TemporaryFile) -> Bool {
        file.size > 0 && (file.name.count > 0 || (file.extent < 0 && file.opens > 0))
    }

    struct Space {
        private var bits = InlineArray<8192, UInt64>(repeating: 0)
        private var cursor = 0

        mutating func take(_ first: Int, _ count: Int, _ limit: Int) -> Bool {
            guard first >= 0, count <= limit - first else { return false }
            for i in first..<(first + count) where bits[i >> 6] & (1 << (i & 63)) != 0 { return false }
            for i in first..<(first + count) { bits[i >> 6] |= 1 << (i & 63) }
            return true
        }

        mutating func release(_ start: Int, _ count: Int) {
            if count == 0 { return }
            cursor = min(cursor, start)
            for i in start..<(start + count) {
                let mask: UInt64 = 1 << (i & 63)
                precondition(bits[i >> 6] & mask != 0)
                bits[i >> 6] &= ~mask
            }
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

    // The current map can be adjusted in place for small changes. Only
    // treat it as reusable after a successful commit. A direct writer
    // needs a new contiguous prefix and still plans the whole bank.
    var mapped = false
    var occupied = Space()

    mutating func forget(_ i: Int) {
        if mapped { occupied.release(Int(saved[i].first), Int(saved[i].count)) }
        saved[i] = Place()
    }

    mutating func place(_ i: Int, _ n: Int, _ limit: Int) -> Bool {
        let old = Int(saved[i].count), start = Int(saved[i].first)
        if old == n { return true }
        occupied.release(start, old)
        if occupied.take(start, n, limit) {
            saved[i].planned = UInt32(start)
        } else {
            guard let slot = occupied.allocate(n, limit), occupied.take(slot, n, limit) else { return false }
            saved[i].planned = UInt32(slot)
        }
        return true
    }

    mutating func plan(_ files: DataVolume.FileView, _ active: Range<Int>, _ limit: Int) -> Bool {
        // Keep existing offsets stable so a SQLite transaction cannot force
        // all installed files to move. A compact rewrite to the inactive
        // bank is always possible when the sum of live allocations fits.
        var space = Space()
        var prefix = 0
        if let i = staged, Self.live(files[i]) {
            prefix = PackagePool.count(files[i].size)
            guard space.take(0, prefix, limit) else { return false }
            saved[i].planned = 0
        }
        for i in active where staged != i && Self.live(files[i]) {
            let n = PackagePool.count(files[i].size)
            let start = saved[i].first
            saved[i].planned = saved[i].count >= n && space.take(Int(start), n, limit) ? start : .max
        }
        for i in active where Self.live(files[i]) && saved[i].planned == .max {
            let n = PackagePool.count(files[i].size)
            guard let start = space.allocate(n, limit) else {
                var pos = prefix
                for j in active where staged != j && Self.live(files[j]) {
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
