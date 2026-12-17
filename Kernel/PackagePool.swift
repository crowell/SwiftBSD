#if PACKAGES && XFCE
// The VM and ELF loader borrow contiguous spans. Give each live file a
// contiguous run in the desktop payload window, keeping its logical inode
// stable when an unpinned run moves. No guest address is stored on disk.
struct PackagePool {
    struct Block {
        var owner: UInt16 = 0   // zero means free, disk indices start at 32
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
            blocks[i] = Block(owner: UInt16(index))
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
        let left = Self.count(files[index].size) == 0 ? blocks.count : files[index].extent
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
        cursor = blocks.count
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
        for i in 0..<entries.count {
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
        if first + count <= blocks.count {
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
            for i in DataVolume.slots where i != index && files[i].size != 0 && files[i].reusable(i) {
                release(i, files[i].run)
                files[i].extent = 0
                files[i].size = 0
            }
            var available = old
            for i in 0..<blocks.count where blocks[i].owner == 0 { available += 1 }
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
