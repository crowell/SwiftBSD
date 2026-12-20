// FreeBSD UFS2. Device addresses are 512-byte sectors. Filesystem
// pointers count fragments relative to the start of the selected partition.
protocol UFSBlockDevice {
    var sectors: UInt64 { get }
    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool
}

protocol UFSWritableDevice: UFSBlockDevice {
    var maxWriteBytes: Int { get }
    func write(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool
    func flush() -> Bool
    func primary(_ sector: UInt64, _ bytes: Span<UInt8>, dirty: Bool) -> Bool
}

extension UFSWritableDevice {
    var maxWriteBytes: Int { 65536 }

    func primary(_ sector: UInt64, _ bytes: Span<UInt8>, dirty: Bool) -> Bool {
        write(sector, from: bytes) && flush()
    }
}

// One exclusively mounted primary, with all state transitions serialized
// by its owner. Pending means data, inode and allocation changes have
// passed their barriers. The device still has its durable dirty marker.
struct UFSCommitGroup: ~Copyable {
    private var image = InlineArray<8192, UInt8>(repeating: 0)
    private var length = 0
    private var edits = 0
    private var since: UInt64 = 0

    // Consume the candidate before changing anything. A failed edit
    // cannot publish the clean image of a previous successful edit.
    mutating func reuse(now: UInt64) -> Bool {
        if length > 0 {
            length = 0
            return true
        }
        edits = 0
        since = now
        return false
    }

    mutating func stage(_ source: Span<UInt8>, now: UInt64, interval: UInt64) -> Bool {
        precondition(length == 0 && source.count > 0 && source.count <= 8192 && source.count % 512 == 0)
        edits += 1
        guard edits < 16 && now &- since < interval else { return false }
        let input = source.bytes
        var target = image.mutableSpan
        var bytes = target.mutableBytes
        for i in stride(from: 0, to: source.count, by: 16) {
            bytes.storeBytes(of: input.load(fromByteOffset: i, as: UInt128.self),
                             toByteOffset: i, as: UInt128.self)
        }
        length = source.count
        return true
    }

    func read(into target: inout MutableSpan<UInt8>) -> Bool {
        guard length > 0 && target.count >= length else { return false }
        let input = image.span.bytes
        var bytes = target.mutableBytes
        for i in stride(from: 0, to: length, by: 16) {
            bytes.storeBytes(of: input.load(fromByteOffset: i, as: UInt128.self),
                             toByteOffset: i, as: UInt128.self)
        }
        return true
    }

    mutating func checkpoint(now: UInt64, interval: UInt64,
                             publish: (Span<UInt8>) -> Bool) -> Bool {
        guard length > 0 && now &- since >= interval else { return true }
        let size = length
        length = 0
        return publish(image.span.extracting(0..<size))
    }
}

private typealias UFSSector = InlineArray<512, UInt8>

private extension Span where Element == UInt8 {
    func ufs16(_ i: Int) -> UInt64 {
        UInt64(bytes.load(fromByteOffset: i, as: UInt16.self))
    }
    func ufs32(_ i: Int) -> UInt64 {
        UInt64(bytes.load(fromByteOffset: i, as: UInt32.self))
    }
    func ufs64(_ i: Int) -> UInt64 {
        bytes.load(fromByteOffset: i, as: UInt64.self)
    }

    // ffs_calc_sbhash and ffs_verify_dinode_ckhash use CRC-32C with
    // an all-ones seed, no final complement and a zeroed check field.
    func ufsCRC(_ initial: UInt32 = .max, zero: Int = -4, polynomial: UInt32 = 0x82f63b78) -> UInt32 {
        #if arch(arm64) && hasFeature(Embedded) && NATIVE_DISK
        // UFS inodes, cylinder groups and superblocks consist of whole
        // 32-byte chunks. Clear just the checksum field in registers.
        // The loader can run before global storage has been initialized.
        if polynomial == 0x82f63b78, count % 32 == 0, zero % 4 == 0, SMP.localCRC32 {
            var crc = initial
            let input = bytes
            var offset = 0
            while offset < count {
                var a = input.load(fromByteOffset: offset, as: UInt64.self)
                var b = input.load(fromByteOffset: offset + 8, as: UInt64.self)
                var c = input.load(fromByteOffset: offset + 16, as: UInt64.self)
                var d = input.load(fromByteOffset: offset + 24, as: UInt64.self)
                if zero >= offset && zero < offset + 32 {
                    let mask: UInt64 = zero & 4 == 0 ? 0xffff_ffff_0000_0000 : 0x0000_0000_ffff_ffff
                    switch (zero - offset) / 8 {
                    case 0: a &= mask
                    case 1: b &= mask
                    case 2: c &= mask
                    default: d &= mask
                    }
                }
                crc = arm64_crc32c_words(crc, a, b, c, d)
                offset += 32
            }
            return crc
        }
        #endif
        // Build the byte table locally. The boot loader may call this
        // before the kernel has initialized writable global storage.
        var table = InlineArray<256, UInt32>(repeating: 0)
        var bit: UInt32 = 1
        var stride = 128
        while stride > 0 {
            bit = (bit >> 1) ^ (bit & 1 == 0 ? 0 : polynomial)
            var i = 0
            while i < 256 {
                table[i + stride] = table[i] ^ bit
                i += stride * 2
            }
            stride /= 2
        }
        var crc = initial
        for i in 0..<count {
            let byte: UInt8 = i < zero || i >= zero + 4 ? self[i] : 0
            crc = (crc >> 8) ^ table[Int(UInt8(truncatingIfNeeded: crc) ^ byte)]
        }
        return crc
    }
}

struct UFSInode {
    let inode, mode, links, uid, gid, size, blocks, generation: UInt64
    let atime, atimeNanos, mtime, mtimeNanos: UInt64
    var directory: Bool { mode & 0o170000 == 0o040000 }
    var regular: Bool { mode & 0o170000 == 0o100000 }
    var symlink: Bool { mode & 0o170000 == 0o120000 }
    fileprivate var addresses = InlineArray<15, UInt64>(repeating: 0)

    // sys/ufs/ufs/dinode.h, struct ufs2_dinode
    fileprivate init?(_ number: UInt64, _ bytes: Span<UInt8>, check: Bool) {
        guard bytes.count == 256,
              !check || UInt64(bytes.ufsCRC(zero: 244)) == bytes.ufs32(244) else { return nil }
        inode = number
        mode = bytes.ufs16(0)
        links = bytes.ufs16(2)
        uid = bytes.ufs32(4)
        gid = bytes.ufs32(8)
        size = bytes.ufs64(16)
        blocks = bytes.ufs64(24)
        atime = bytes.ufs64(32)
        mtime = bytes.ufs64(40)
        // The nanosecond fields reverse the order of the seconds fields.
        mtimeNanos = bytes.ufs32(64)
        atimeNanos = bytes.ufs32(68)
        generation = bytes.ufs32(80)
        guard links > 0, mode & 0o170000 != 0,
              !directory || (size >= 512 && size <= 0x7fffffff && size % 512 == 0),
              !symlink || (size > 0 && size < 1024) else { return nil }
        for i in 0..<15 { addresses[i] = bytes.ufs64(112 + 8 * i) }
    }
}

struct UFS2<Device: UFSBlockDevice> {
    private var device: Device

    // A worker may use a different queue on the same mounted partition.
    func usingQueue(_ configure: (inout Device) -> Void) -> Self {
        var copy = self
        configure(&copy.device)
        precondition(copy.device.sectors == device.sectors)
        return copy
    }
    let start, blockSize, fragmentSize, fragments, fsid: UInt64
    let maximumFileSize: UInt64
    private let groups, inodesPerGroup, fragmentsPerGroup: UInt64
    private let backup, inodes, data, summary, summaryEnd: UInt64
    private let checkInodes: Bool

    // sys/ufs/ffs/fs.h, struct fs. Only the first three sectors contain
    // fields we need. Stream the remaining padding through the CRC if set.
    init?(_ device: Device, start: UInt64 = 0, sectors: UInt64? = nil) {
        let capacity = device.sectors
        guard start <= capacity else { return nil }
        let length = sectors ?? (capacity - start)
        guard length >= 144, length <= capacity - start else { return nil }
        self.device = device
        self.start = start
        var header = InlineArray<1536, UInt8>(repeating: 0)
        var target = header.mutableSpan
        guard device.read(start + 128, into: &target) else { return nil }
        let bytes = header.span
        let sbSize = bytes.ufs32(104)
        guard bytes.ufs32(1372) == 0x19540119, bytes.ufs64(1000) == 65536,
              bytes.ufs32(1320) == 120, sbSize >= 1536, sbSize <= 8192,
              sbSize % 512 == 0 else { return nil }
        let checks = bytes.ufs32(1312) & 0x200 == 0 ? 0 : bytes.ufs32(1308)
        if checks & 1 != 0 {
            var crc = bytes.ufsCRC(zero: 1304)
            var padding = UFSSector(repeating: 0)
            for i in 3..<(sbSize / 512) {
                var span = padding.mutableSpan
                guard device.read(start + 128 + i, into: &span) else { return nil }
                crc = padding.span.ufsCRC(crc)
            }
            guard UInt64(crc) == bytes.ufs32(1304) else { return nil }
        }
        fsid = bytes.ufs64(144)
        checkInodes = checks & 4 != 0
        blockSize = bytes.ufs32(48)
        fragmentSize = bytes.ufs32(52)
        let frag = bytes.ufs32(56)
        guard blockSize >= 4096, blockSize <= 65536, blockSize.nonzeroBitCount == 1,
              fragmentSize >= 512, fragmentSize.nonzeroBitCount == 1,
              frag >= 1, frag <= 8, frag * fragmentSize == blockSize,
              bytes.ufs32(116) == blockSize / 8, bytes.ufs32(120) == blockSize / 256,
              bytes.ufs32(100) == UInt64(fragmentSize.trailingZeroBitCount - 9) else { return nil }
        let pointers = blockSize / 8
        let blocks = 12 + pointers + pointers * pointers + pointers * pointers * pointers
        maximumFileSize = min(bytes.ufs64(1328), blocks * blockSize - 1)
        groups = bytes.ufs32(44)
        inodesPerGroup = bytes.ufs32(184)
        fragmentsPerGroup = bytes.ufs32(188)
        fragments = bytes.ufs64(1080)
        backup = bytes.ufs32(8)
        inodes = bytes.ufs32(16)
        data = bytes.ufs32(20)
        let cg = bytes.ufs32(12)
        let perBlock = blockSize / 256
        // The factors of both group products are 32-bit. Bound the
        // fragment count before converting any fragment into sectors.
        guard groups > 0, inodesPerGroup >= perBlock, inodesPerGroup % perBlock == 0,
              groups * inodesPerGroup <= (1 << 32) - perBlock,
              fragments <= length / (fragmentSize / 512),
              fragments <= groups * fragmentsPerGroup,
              fragments > (groups - 1) * fragmentsPerGroup,
              backup == ((73728 + blockSize - 1) / blockSize) * frag,
              cg == backup + ((8192 + blockSize - 1) / blockSize) * frag,
              inodes == cg + frag, data == inodes + inodesPerGroup / (fragmentSize / 256),
              data < fragmentsPerGroup, fragmentsPerGroup % frag == 0,
              data <= fragments - (groups - 1) * fragmentsPerGroup else { return nil }
        summary = bytes.ufs64(1096)
        let summaryBytes = bytes.ufs32(156)
        guard summary >= data, summary < fragments, summaryBytes >= groups * 16,
              summaryBytes % fragmentSize == 0,
              summaryBytes / fragmentSize <= fragments - summary else { return nil }
        summaryEnd = summary + summaryBytes / fragmentSize
        guard stat(2)?.directory == true else { return nil }
    }

    // ffs_statfs uses fragment units. Read current summary totals after
    // each commit, checking the primary superblock before trusting counts.
    func usage() -> (blocks: UInt64, free: UInt64, files: UInt64, available: UInt64)? {
        var storage = InlineArray<8192, UInt8>(repeating: 0)
        var target = storage.mutableSpan
        guard device.read(start + 128, into: &target) else { return nil }
        let p = storage.span
        let size = Int(p.ufs32(104))
        guard p.ufs64(144) == fsid, p.ufs32(1372) == 0x19540119,
              p.ufs32(48) == blockSize, p.ufs32(52) == fragmentSize,
              p.ufs64(1080) == fragments, size >= 1536, size <= 8192, size % 512 == 0 else { return nil }
        if p.ufs32(1312) & 0x200 != 0, p.ufs32(1308) & 1 != 0 {
            guard UInt64(p.extracting(0..<size).ufsCRC(zero: 1304)) == p.ufs32(1304) else { return nil }
        }
        let blocks = p.ufs64(1088), files = groups * inodesPerGroup - 2
        let frag = blockSize / fragmentSize
        let freeBlocks = p.ufs64(1016), freeFragments = p.ufs64(1032)
        let pending = p.ufs64(1104) / (fragmentSize / 512)
        let inodes = p.ufs64(1024), pendingInodes = p.ufs32(1112)
        guard blocks <= fragments, freeBlocks <= blocks / frag, freeFragments <= blocks - freeBlocks * frag,
              pending <= blocks - freeBlocks * frag - freeFragments,
              inodes <= files, pendingInodes <= files - inodes else { return nil }
        return (blocks, freeBlocks * frag + freeFragments + pending, files, inodes + pendingInodes)
    }

    func stat(_ number: UInt64) -> UFSInode? {
        guard number >= 2, number < groups * inodesPerGroup else { return nil }
        let base = number / inodesPerGroup * fragmentsPerGroup + inodes
        let sector = start + base * (fragmentSize / 512) + number % inodesPerGroup / 2
        var block = UFSSector(repeating: 0)
        var target = block.mutableSpan
        guard device.read(sector, into: &target) else { return nil }
        let i = Int(number % 2) * 256
        let n = blockSize / 8
        guard let file = UFSInode(number, block.span.extracting(i..<(i + 256)), check: checkInodes),
              file.size <= (12 + n + n * n + n * n * n) * blockSize else { return nil }
        return file
    }

    // Only a direct block at EOF can occupy a fractional block. In later
    // cylinder groups the space before the backup superblock is usable.
    private func sector(_ pointer: UInt64, length: UInt64) -> UInt64? {
        let count = (length + fragmentSize - 1) / fragmentSize
        let frag = blockSize / fragmentSize
        let relative = pointer % fragmentsPerGroup
        guard pointer < fragments, count <= fragments - pointer,
              pointer % frag + count <= frag,
              relative >= data || (pointer >= fragmentsPerGroup && relative + count <= backup),
              pointer >= summaryEnd || pointer + count <= summary else { return nil }
        return start + pointer * (fragmentSize / 512)
    }

    // One leaf sector describes 64 file blocks. Reuse it during a
    // sequential read without retaining mutable state between requests.
    private struct Indirect {
        var address: UInt64 = 0
        var bytes = UFSSector(repeating: 0)
    }

    // A zero pointer at any depth represents a hole. Never use zero as
    // a disk address. Fetch only the sector containing an indirect slot.
    private func fileSector(_ file: UFSInode, block: UInt64, cache: inout Indirect) -> UInt64? {
        if block < 12 {
            let pointer = file.addresses[Int(block)]
            let length = min(blockSize, file.size - block * blockSize)
            return pointer == 0 ? 0 : sector(pointer, length: length)
        }
        let n = blockSize / 8
        var index = block - 12
        var stride: UInt64 = 1
        var level = 12
        while index >= stride * n {
            guard level < 14 else { return nil }
            index -= stride * n
            stride *= n
            level += 1
        }
        var pointer = file.addresses[level]
        while stride > 0 {
            if pointer == 0 { return 0 }
            let slot = index / stride
            guard let address = sector(pointer, length: blockSize) else { return nil }
            let wanted = address + slot / 64
            if cache.address != wanted {
                var target = cache.bytes.mutableSpan
                guard device.read(wanted, into: &target) else { return nil }
                cache.address = wanted
            }
            pointer = cache.bytes.span.ufs64(Int(slot % 64) * 8)
            index %= stride
            stride /= n
        }
        return pointer == 0 ? 0 : sector(pointer, length: blockSize)
    }

    // Return the byte count, zero at EOF, or nil on failure. The caller
    // must discard the destination on failure, including any partial data.
    func read(_ file: UFSInode, offset: UInt64, into bytes: inout MutableSpan<UInt8>) -> Int? {
        guard file.regular || file.symlink else { return nil }
        return readPayload(file, offset: offset, into: &bytes)
    }

    private func readPayload(_ file: UFSInode, offset: UInt64, into bytes: inout MutableSpan<UInt8>) -> Int? {
        guard offset < file.size else { return 0 }
        let count = Int(min(UInt64(bytes.count), file.size - offset))
        if file.symlink && file.size < 120 {
            for i in 0..<count {
                let j = Int(offset) + i
                bytes[i] = UInt8(truncatingIfNeeded: file.addresses[j / 8] >> (j % 8 * 8))
            }
            return count
        }
        var pos = 0
        var cache = Indirect()
        var bounce = UFSSector(repeating: 0)
        while pos < count {
            let current = offset + UInt64(pos)
            let within = current % blockSize
            let end = pos + min(count - pos, Int(blockSize - within))
            guard let base = fileSector(file, block: current / blockSize, cache: &cache) else { return nil }
            if base == 0 {
                var chunk = bytes._mutatingExtracting(pos..<end)
                chunk.update(repeating: 0)
                pos = end
                continue
            }
            var addr = base + within / 512
            var skip = Int(within % 512)
            while pos < end {
                if skip == 0 && end - pos >= 512 {
                    let amount = (end - pos) & ~511
                    var chunk = bytes._mutatingExtracting(pos..<(pos + amount))
                    guard device.read(addr, into: &chunk) else { return nil }
                    addr += UInt64(amount / 512)
                    pos += amount
                } else {
                    var chunk = bounce.mutableSpan
                    guard device.read(addr, into: &chunk) else { return nil }
                    let amount = min(512 - skip, end - pos)
                    for i in 0..<amount { bytes[pos + i] = bounce[skip + i] }
                    skip = 0
                    addr += 1
                    pos += amount
                }
            }
        }
        return count
    }

    // sys/ufs/ufs/dir.h. Entries never cross a DIRBLKSIZ boundary. A
    // callback returning false stops a successful walk, including . and ..
    func visit(_ directory: UFSInode, _ body: (Span<UInt8>, UInt64) -> Bool) -> Bool {
        visit(directory, cached: Span(), body)
    }

    private func visit(_ directory: UFSInode, cached: Span<UInt8>,
                       _ body: (Span<UInt8>, UInt64) -> Bool) -> Bool {
        guard directory.directory else { return false }
        if !cached.isEmpty {
            guard cached.count == directory.size else { return false }
            var pos = 0
            while pos < cached.count {
                guard let more = entries(cached.extracting(pos..<(pos + 512)), body) else { return false }
                if !more { return true }
                pos += 512
            }
            return true
        }
        var buffer = UFSSector(repeating: 0)
        var cache = Indirect()
        var base: UInt64 = 0
        for s in 0..<(directory.size / 512) {
            let within = s % (blockSize / 512)
            if within == 0 {
                guard let addr = fileSector(directory, block: s / (blockSize / 512), cache: &cache),
                      addr != 0 else { return false }
                base = addr
            }
            var target = buffer.mutableSpan
            guard device.read(base + within, into: &target) else { return false }
            guard let more = entries(buffer.span, body) else { return false }
            if !more { return true }
        }
        return true
    }

    private func entries(_ bytes: Span<UInt8>, _ body: (Span<UInt8>, UInt64) -> Bool) -> Bool? {
        var i = 0
        while i < 512 {
            guard i <= 504 else { return nil }
            let child = bytes.ufs32(i)
            let record = Int(bytes.ufs16(i + 4))
            guard record >= 12, record % 4 == 0, i + record <= 512 else { return nil }
            if child != 0 && !(child == 1 && bytes[i + 6] == 14) {
                let length = Int(bytes[i + 7])
                guard child >= 2, child < groups * inodesPerGroup,
                      length > 0, 8 + length < record, bytes[i + 8 + length] == 0 else { return nil }
                let name = bytes.extracting((i + 8)..<(i + 8 + length))
                for j in 0..<length where name[j] == 0 || name[j] == 47 { return nil }
                if !body(name, child) { return false }
            }
            i += record
        }
        return true
    }

    func lookup(_ directory: UFSInode, _ name: Span<UInt8>) -> UFSInode? {
        lookup(directory, name, cached: Span())
    }

    private func lookup(_ directory: UFSInode, _ name: Span<UInt8>, cached: Span<UInt8>) -> UFSInode? {
        guard name.count > 0, name.count <= 255 else { return nil }
        var found: UInt64 = 0
        guard visit(directory, cached: cached, { entry, number in
            guard entry.count == name.count else { return true }
            for i in 0..<name.count where entry[i] != name[i] { return true }
            found = number
            return false
        }), found != 0 else { return nil }
        return stat(found)
    }

    // Manifest paths are grouped by directory. Keep a single directory only
    // during the read-only EFI walk. Never share it with the writable mount.
    struct BootReader {
        private let fs: UFS2
        private var parent: UFSInode?
        private var prefix = InlineArray<1024, UInt8>(repeating: 0)
        private var length = 0
        private var data = InlineArray<65536, UInt8>(repeating: 0)

        init(_ fs: UFS2) { self.fs = fs }

        private func matches(_ path: Span<UInt8>) -> Bool {
            guard path.count == length else { return false }
            for i in 0..<length where prefix[i] != path[i] { return false }
            return true
        }

        mutating func readExact(_ path: Span<UInt8>, into output: inout MutableSpan<UInt8>) -> Bool {
            guard path.count > 1, path.count < 1024, path[0] == 47 else { return false }
            var split = path.count
            while path[split - 1] != 47 { split -= 1 }
            let dir = path.extracting(0..<split)
            if !matches(dir) {
                guard let node = fs.lookup(dir), node.directory else { return false }
                length = 0 // A failed refill may have overwritten the old directory.
                if node.size <= data.count {
                    let source = fs
                    var buffer = data.mutableSpan._consumingExtracting(0..<Int(node.size))
                    guard source.readPayload(node, offset: 0, into: &buffer) == Int(node.size) else { return false }
                }
                for i in 0..<split { prefix[i] = path[i] }
                length = split
                parent = node
            }
            guard let parent else { return false }
            let count = parent.size <= data.count ? Int(parent.size) : 0
            guard let node = fs.lookup(parent, path.extracting(split...), cached: data.span.extracting(0..<count)),
                  let file = node.symlink ? fs.lookup(path) : node, file.regular,
                  file.size == output.count else { return false }
            return fs.read(file, offset: 0, into: &output) == Int(file.size)
        }
    }

    // Absolute paths are local to this filesystem. Relative link targets
    // begin at their containing directory. Resolve links iteratively.
    func lookup(_ path: Span<UInt8>, follow: Bool = true) -> UFSInode? {
        guard path.count > 0, path.count < 1024, path[0] == 47,
              let root = stat(2) else { return nil }
        var pending = InlineArray<1024, UInt8>(repeating: 0)
        var first = 1024 - path.count
        for i in 0..<path.count { pending[first + i] = path[i] }
        var node = root
        var links = 0
        while first < 1024 {
            guard node.directory else { return nil }
            if pending[first] == 47 { first += 1; continue }
            var end = first
            while end < 1024 && pending[end] != 47 { end += 1 }
            guard let child = lookup(node, pending.span.extracting(first..<end)) else { return nil }
            first = end
            if child.symlink && (follow || first < 1024) {
                links += 1
                guard links <= 32, child.size < UInt64(first) else { return nil }
                first -= Int(child.size)
                var link = pending.mutableSpan._consumingExtracting(first..<end)
                guard read(child, offset: 0, into: &link) == Int(child.size) else { return nil }
                if pending[first] == 47 { node = root }
            } else {
                node = child
            }
        }
        return node
    }
}

extension UFS2 {
    // Probe an unpartitioned volume or the partition layouts used by the
    // FreeBSD release memsticks. Always confine reads to the chosen range.
    static func mount(_ device: Device) -> Self? {
        let size = device.sectors
        guard size >= 144 else { return nil }
        var mbr = UFSSector(repeating: 0)
        var target = mbr.mutableSpan
        guard device.read(0, into: &target) else { return nil }
        let bytes = mbr.span
        if bytes.ufs16(510) == 0xaa55 {
            for i in 0..<4 where bytes[450 + i * 16] == 0xee {
                return gpt(device, size)
            }
            for i in 0..<4 where bytes[450 + i * 16] == 0xa5 {
                let first = bytes.ufs32(454 + i * 16)
                let count = bytes.ufs32(458 + i * 16)
                guard first > 0, count >= 2, first < size, count <= size - first else { return nil }
                if let fs = bsd(device, first, count) { return fs }
            }
        }
        return Self(device)
    }

    private static func bsd(_ device: Device, _ first: UInt64, _ count: UInt64) -> Self? {
        var label = UFSSector(repeating: 0)
        var target = label.mutableSpan
        guard device.read(first + 1, into: &target) else { return nil }
        let bytes = label.span
        guard bytes.ufs32(0) == 0x82564557 else { return Self(device, start: first, sectors: count) }
        let parts = Int(bytes.ufs16(138))
        guard bytes.ufs32(132) == 0x82564557, bytes.ufs32(40) == 512,
              parts >= 3, parts <= 20 else { return nil }
        var sum: UInt64 = 0
        for i in 0..<(74 + 8 * parts) { sum ^= bytes.ufs16(i * 2) }
        guard sum == 0 else { return nil }
        let raw = bytes.ufs32(148 + 2 * 16 + 4)
        for i in 0..<parts where bytes[160 + i * 16] == 7 {
            let offset = bytes.ufs32(152 + i * 16)
            let length = bytes.ufs32(148 + i * 16)
            guard offset >= raw, offset - raw < count, length <= count - (offset - raw) else { return nil }
            if let fs = Self(device, start: first + (offset - raw), sectors: length) { return fs }
        }
        return nil
    }

    private static func gpt(_ device: Device, _ size: UInt64) -> Self? {
        var header = UFSSector(repeating: 0)
        var target = header.mutableSpan
        guard device.read(1, into: &target) else { return nil }
        let bytes = header.span
        let first = bytes.ufs64(40), last = bytes.ufs64(48)
        let table = bytes.ufs64(72), count = bytes.ufs32(80)
        let polynomial: UInt32 = 0xedb88320
        guard bytes.ufs64(0) == 0x5452415020494645, bytes.ufs32(8) == 0x10000,
              bytes.ufs32(12) == 92, bytes.ufs64(24) == 1,
              UInt64(~bytes.extracting(0..<92).ufsCRC(zero: 16, polynomial: polynomial)) == bytes.ufs32(16),
              first <= last, last < size - 1, table >= 2, table < first,
              bytes.ufs32(84) == 128, count > 0, count <= 4096,
              (count + 3) / 4 <= first - table else { return nil }
        var entries = UFSSector(repeating: 0)
        var checksum: UInt32 = .max
        var start: UInt64 = 0, length: UInt64 = 0
        for i in 0..<((count + 3) / 4) {
            var dst = entries.mutableSpan
            guard device.read(table + i, into: &dst) else { return nil }
            let n = Int(min(4, count - 4 * i))
            let sector = entries.span.extracting(0..<(128 * n))
            checksum = sector.ufsCRC(checksum, polynomial: polynomial)
            for j in 0..<n where start == 0 {
                let p = j * 128
                // FreeBSD UFS GUID 516e7cb6-6ecf-11d6-8ff8-00022d09712b.
                guard sector.ufs64(p) == 0x11d66ecf516e7cb6,
                      sector.ufs64(p + 8) == 0x2b71092d0200f88f else { continue }
                start = sector.ufs64(p + 32)
                let end = sector.ufs64(p + 40)
                guard first <= start, start <= end, end <= last else { return nil }
                length = end - start + 1
            }
        }
        guard UInt64(~checksum) == bytes.ufs32(88), length > 0 else { return nil }
        return Self(device, start: start, sectors: length)
    }
}

// Mutation is opt-in. The boot reader does not have a write capability.
// Operations require an exclusively held volume and a serialized caller.
private extension MutableSpan where Element == UInt8 {
    mutating func putUFS(_ value: UInt64, _ offset: Int, _ width: Int = 4) {
        for i in 0..<width { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }

    mutating func adjustUFS(_ offset: Int, _ change: Int, _ width: Int = 4) -> Bool {
        let old = width == 4 ? span.ufs32(offset) : span.ufs64(offset)
        guard old <= (width == 4 ? UInt64(Int32.max) : UInt64(Int64.max)),
              change >= 0 ? UInt64(change) <= UInt64(width == 4 ? Int(Int32.max) : Int.max) - old
                          : UInt64(-change) <= old else { return false }
        putUFS(UInt64(Int(old) + change), offset, width)
        return true
    }

    mutating func setUFSBit(_ offset: Int, _ bit: Int, _ on: Bool) {
        let mask: UInt8 = 1 << (bit & 7)
        if on { self[offset + bit / 8] |= mask } else { self[offset + bit / 8] &= ~mask }
    }

    // Maximal free fragment runs in a partially allocated filesystem block.
    mutating func accountFragments(_ mask: Int, frag: Int, change: Int) -> Bool {
        var run = 0
        for i in 0...frag {
            if mask & (1 << i) != 0 {
                run += 1
            } else if run != 0 {
                if run < frag && !adjustUFS(52 + 4 * run, change) { return false }
                run = 0
            }
        }
        return true
    }

    // ffs_clusteracct. The final bucket also counts longer clusters.
    mutating func accountCluster(_ block: Int, limit: Int, freeing: Bool) -> Bool {
        if limit == 0 { return true }
        let index = Int(span.ufs32(108)), sums = Int(span.ufs32(104))
        let total = Int(span.ufs32(112))
        guard block < total, span.ufsBit(index, block) != freeing else { return false }
        var before = 0, after = 0
        while before < limit && before < block && span.ufsBit(index, block - 1 - before) { before += 1 }
        while after < limit && block + 1 + after < total && span.ufsBit(index, block + 1 + after) { after += 1 }
        let change = freeing ? 1 : -1
        guard adjustUFS(sums + min(limit, before + 1 + after) * 4, change),
              before == 0 || adjustUFS(sums + before * 4, -change),
              after == 0 || adjustUFS(sums + after * 4, -change) else { return false }
        setUFSBit(index, block, freeing)
        return true
    }
}

private extension Span where Element == UInt8 {
    func ufsBit(_ offset: Int, _ bit: Int) -> Bool {
        self[offset + bit / 8] & (1 << (bit & 7)) != 0
    }
}

// A write may touch any range of the three-level UFS2 pointer tree.
// The preflight counts allocated fragments and checks aliasing in bounded
// bitmap windows. Move the window and repeat for references further out.
private struct UFSResize {
    let old, size: UInt64
    let writing: Range<UInt64>
    let owner: UInt64
    var group: UInt64
    var hint = 0
    var reserve = 0
    var tail = 0
    var tailAddress: UInt64 = 0
    var held: UInt64 = 0
    var live: UInt64 = 0
    var building = false
    var retiring = false
    var releaseNeeded = false
    var digest = UInt32.max
    var first: UInt64 = 0
    var next = UInt64.max
    var seen = InlineArray<65536, UInt8>(repeating: 0)

    init(_ file: UFSInode, size: UInt64, writing: Range<UInt64>, group: UInt64) {
        self.old = file.size
        self.size = size
        self.writing = writing
        self.owner = group
        self.group = group
    }

    func touched(_ lo: UInt64, _ hi: UInt64) -> Bool {
        if writing.isEmpty { return size > old && lo < size && hi >= size }
        return lo < writing.upperBound && hi > writing.lowerBound
    }

    // Each extent is contained in one naturally aligned filesystem block
    // of at most eight fragments. Windows start on eight-fragment bounds.
    mutating func track(_ ptr: UInt64, _ count: Int) -> Bool {
        held += UInt64(count)
        if ptr < first { return true }
        if ptr - first >= UInt64(seen.count * 8) {
            next = min(next, ptr & ~7)
            return true
        }
        let index = Int((ptr - first) / 8)
        let mask = UInt8(truncatingIfNeeded: ((1 << count) - 1) << (Int(ptr & 7)))
        guard seen[index] & mask == 0 else { return false }
        seen[index] |= mask
        return true
    }

    mutating func restart() {
        first = next
        next = .max
        if first != .max {
            var bitmap = seen.mutableSpan
            bitmap.update(repeating: 0)
        }
        held = 0
        live = 0
        reserve = 0
        tail = 0
        digest = .max
    }
}

// One checked cylinder group at a time, plus its summary entry and the
// primary superblock. Keep workspace bounded even on a multi-TiB disk.
private struct UFSChange {
    var writing: Range<UInt64> = 0..<0
    var sb = InlineArray<8192, UInt8>(repeating: 0)
    var group = InlineArray<65536, UInt8>(repeating: 0)
    var counts = UFSSector(repeating: 0)
    var current: UInt64?
    var started = false
    var modified = false
    var retiringMap: UInt32?
    var superSize: Int { Int(sb.span.ufs32(104)) }
    var cgSize: Int { Int(sb.span.ufs32(160)) }
    var clusters: Int { Int(sb.span.ufs32(1316)) }

    mutating func adjust(_ offset: Int, _ delta: Int) -> Bool {
        modified = true
        var cg = group.mutableSpan
        var superblock = sb.mutableSpan
        return cg.adjustUFS(24 + offset * 4, delta) && superblock.adjustUFS(1008 + offset * 8, delta, 8)
    }

    // Zero denotes allocated, one denotes free. Each change may cross
    // at most one full-block / partial-block accounting boundary.
    mutating func mark(_ local: Int, count: Int, frag: Int, freeing: Bool) -> Bool {
        let block = local / frag
        let shift = (block * frag) & 7
        let index = Int(group.span.ufs32(96)) + (block * frag) / 8
        let full = (1 << frag) - 1
        let old = (Int(group[index]) >> shift) & full
        let mask = ((1 << count) - 1) << (local % frag)
        guard mask <= full, old & mask == (freeing ? 0 : mask) else { return false }
        let next = old ^ mask
        let freeDelta = (next == full ? 0 : next.nonzeroBitCount) - (old == full ? 0 : old.nonzeroBitCount)
        if (old == full || next == full) && !adjust(1, next == full ? 1 : -1) { return false }
        guard adjust(3, freeDelta) else { return false }
        let limit = clusters
        var cg = group.mutableSpan
        guard cg.accountFragments(old, frag: frag, change: -1),
              cg.accountFragments(next, frag: frag, change: 1) else { return false }
        if (old == full || next == full) && !cg.accountCluster(block, limit: limit, freeing: next == full) {
            return false
        }
        cg[index] ^= UInt8(mask << shift)
        return true
    }
}

extension UFS2 where Device: UFSWritableDevice {
    // Reject a dirty volume, unsupported mount features, snapshots,
    // pending frees, stale device identity and non-installer filesystems.
    private func loadSuper(_ edit: inout UFSChange) -> Bool {
        var target = edit.sb.mutableSpan
        guard device.read(start + 128, into: &target) else { return false }
        let p = edit.sb.span
        let size = edit.superSize
        let label = "SwiftBSD_RW\0".utf8Span.span
        for i in 0..<label.count where p[680 + i] != label[i] { return false }
        guard p[209] == 1, p.ufs32(1312) & ~0x68a == 0, p.ufs32(1312) & 0x200 != 0,
              p.ufs32(1308) == 7, checkInodes, p.ufs64(144) == fsid, fsid != 0,
              p.ufs32(1372) == 0x19540119, p.ufs64(1000) == 65536,
              size >= 1536, size <= 8192, size % 512 == 0,
              p.ufs32(48) == blockSize, p.ufs32(52) == fragmentSize, p.ufs32(56) == blockSize / fragmentSize,
              p.ufs32(44) == groups, p.ufs32(184) == inodesPerGroup,
              p.ufs32(188) == fragmentsPerGroup, p.ufs64(1080) == fragments,
              p.ufs32(8) == backup, p.ufs32(12) == inodes - blockSize / fragmentSize,
              p.ufs32(16) == inodes, p.ufs32(20) == data,
              p.ufs64(1096) == summary, summary == data, summaryEnd <= fragmentsPerGroup,
              p.ufs32(160) >= fragmentSize, p.ufs32(160) <= blockSize, p.ufs32(160) % fragmentSize == 0,
              edit.clusters <= 64, p.ufs64(864) == 0, p.ufs64(1104) == 0, p.ufs32(1112) == 0,
              p.ufs32(1216) == 0,
              UInt64(p.extracting(0..<size).ufsCRC(zero: 1304)) == p.ufs32(1304) else { return false }
        for i in 0..<20 where p.ufs32(1116 + 4 * i) != 0 { return false }
        return true
    }

    func writable() -> Bool {
        var edit = UFSChange()
        return loadSuper(&edit)
    }

    // All writes are bracketed by durable fs_clean transitions. An
    // interrupted operation requires foreground fsck, including on SUJ
    // volumes. We never append records to or replay the FreeBSD journal.
    private func setDirty(_ edit: inout UFSChange, _ dirty: Bool) -> Bool {
        let size = edit.superSize
        var sb = edit.sb.mutableSpan
        sb[209] = dirty ? 0 : 1
        sb[1312] ^= 4 // FS_NEEDSFSCK
        let check = sb.span.extracting(0..<size).ufsCRC(zero: 1304)
        sb.putUFS(UInt64(check), 1304)
        guard device.primary(start + 128, sb.span.extracting(0..<size), dirty: dirty) else { return false }
        edit.started = dirty
        return true
    }

    private func begin(_ edit: inout UFSChange) -> Bool {
        edit.started || setDirty(&edit, true)
    }

    private func cgAddress(_ n: UInt64) -> UInt64 {
        start + (n * fragmentsPerGroup + inodes - blockSize / fragmentSize) * (fragmentSize / 512)
    }

    private func countAddress(_ n: UInt64) -> UInt64 {
        start + summary * (fragmentSize / 512) + n / 32
    }

    private func saveGroup(_ edit: inout UFSChange) -> Bool {
        guard edit.modified else { return true }
        guard let n = edit.current, begin(&edit) else { return false }
        let size = edit.cgSize
        let check = edit.group.span.extracting(0..<size).ufsCRC(zero: 132)
        var cg = edit.group.mutableSpan
        cg.putUFS(UInt64(check), 132)
        for i in 0..<16 { edit.counts[Int(n % 32) * 16 + i] = cg[24 + i] }
        guard device.write(cgAddress(n), from: cg.span.extracting(0..<size)),
              device.write(countAddress(n), from: edit.counts.span) else { return false }
        edit.modified = false
        return true
    }

    private func finish(_ edit: inout UFSChange, now: UInt64) -> Bool {
        guard saveGroup(&edit), edit.started, device.flush() else { return false }
        var sb = edit.sb.mutableSpan
        sb.putUFS(now, 1072, 8)
        return setDirty(&edit, false)
    }

    private func loadGroup(_ n: UInt64, _ edit: inout UFSChange) -> Bool {
        if edit.current == n { return true }
        guard n < groups, saveGroup(&edit) else { return false }
        let size = edit.cgSize
        var target = edit.group.mutableSpan._consumingExtracting(0..<size)
        var counts = edit.counts.mutableSpan
        guard device.read(cgAddress(n), into: &target), device.read(countAddress(n), into: &counts) else { return false }
        let cg = edit.group.span.extracting(0..<size)
        let used = cg.ufs32(92), free = cg.ufs32(96)
        let sum = cg.ufs32(104), cmap = cg.ufs32(108), clusters = cg.ufs32(112)
        let end = cg.ufs32(100)
        let nfrag = min(fragmentsPerGroup, fragments - n * fragmentsPerGroup)
        guard cg.ufs32(4) == 0x090255, cg.ufs32(12) == n, cg.ufs32(20) == nfrag,
              cg.ufs32(116) == inodesPerGroup, cg.ufs32(120) <= inodesPerGroup,
              cg.ufs32(124) == 0, UInt64(cg.ufsCRC(zero: 132)) == cg.ufs32(132),
              end <= UInt64(size), used >= 168, free >= used + (inodesPerGroup + 7) / 8,
              free + (nfrag + 7) / 8 <= end else { return false }
        if edit.clusters != 0 {
            guard sum + 4 >= free + (nfrag + 7) / 8,
                  cmap >= sum + UInt64(edit.clusters + 1) * 4,
                  clusters == nfrag / (blockSize / fragmentSize),
                  cmap + (clusters + 7) / 8 <= end else { return false }
        }
        for i in 0..<16 where edit.counts[Int(n % 32) * 16 + i] != cg[24 + i] { return false }
        edit.current = n
        return true
    }

    private func inodeSector(_ inode: UInt64) -> UInt64 {
        start + (inode / inodesPerGroup * fragmentsPerGroup + inodes) * (fragmentSize / 512)
            + inode % inodesPerGroup / 2
    }

    private func loadInode(_ file: UFSInode, _ storage: inout UFSSector,
                           _ edit: inout UFSChange) -> UFSInode? {
        guard file.inode >= 2, file.inode < groups * inodesPerGroup,
              loadGroup(file.inode / inodesPerGroup, &edit),
              edit.group.span.ufsBit(Int(edit.group.span.ufs32(92)), Int(file.inode % inodesPerGroup)) else { return nil }
        var dst = storage.mutableSpan
        guard device.read(inodeSector(file.inode), into: &dst) else { return nil }
        let slot = Int(file.inode % 2) * 256
        let data = storage.span.extracting(slot..<(slot + 256))
        guard let actual = UFSInode(file.inode, data, check: true), actual.generation == file.generation,
              actual.mode == file.mode, data.ufs32(84) == 0, data.ufs32(88) == 0,
              data.ufs32(92) == 0 else { return nil }
        return actual
    }

    // Read the sector again so updating one inode cannot revert a
    // neighboring inode just created in the same operation.
    private func saveInode(_ number: UInt64, _ image: Span<UInt8>, now: UInt64,
                           touch: Bool = true, changeNanos: UInt64 = 0) -> Bool {
        var block = UFSSector(repeating: 0)
        var dst = block.mutableSpan
        guard device.read(inodeSector(number), into: &dst) else { return false }
        let slot = Int(number % 2) * 256
        var data = block.mutableSpan._consumingExtracting(slot..<(slot + 256))
        for i in 0..<256 { data[i] = image[i] }
        if data.span.ufs16(0) != 0 {
            if touch {
                data.putUFS(now, 40, 8)
                data.putUFS(0, 64)
            }
            // FreeBSD advances di_modrev on every ctime update, including
            // attribute changes which preserve the content timestamps.
            data.putUFS(data.span.ufs64(232) &+ 1, 232, 8)
            data.putUFS(now, 48, 8)
            data.putUFS(changeNanos, 72)
            data.putUFS(UInt64(data.span.ufsCRC(zero: 244)), 244)
        }
        return device.write(inodeSector(number), from: block.span)
    }

    private func allocated(_ ptr: UInt64, _ length: UInt64, _ edit: inout UFSChange) -> Bool {
        guard sector(ptr, length: length) != nil, loadGroup(ptr / fragmentsPerGroup, &edit) else { return false }
        let free = Int(edit.group.span.ufs32(96))
        let start = Int(ptr % fragmentsPerGroup)
        for i in 0..<Int((length + fragmentSize - 1) / fragmentSize) where edit.group.span.ufsBit(free, start + i) {
            return false
        }
        return true
    }

    private func extent(_ size: UInt64, _ block: Int) -> Int {
        let begin = UInt64(block) * blockSize
        guard size > begin else { return 0 }
        return Int((min(blockSize, size - begin) + fragmentSize - 1) / fragmentSize)
    }

    // At most one allocation can be smaller than a full block. Only
    // the final direct block can use a fragment run. Select it before
    // starting the edit, excluding the first 'blocks' full blocks which
    // take() will claim in the same order. A tail may fit even when
    // there are no free whole blocks left on the filesystem.
    private func room(_ blocks: Int, tail: Int, from owner: UInt64,
                      _ edit: inout UFSChange) -> UInt64? {
        if blocks == 0 && tail == 0 { return 0 }
        if edit.sb.span.ufs64(1016) < UInt64(blocks) { return nil }
        let frag = Int(blockSize / fragmentSize)
        let full = (1 << frag) - 1, want = (1 << tail) - 1
        var left = blocks
        var address: UInt64 = 0
        for delta in 0..<groups {
            let n = (owner + delta) % groups
            guard loadGroup(n, &edit) else { return nil }
            if edit.group.span.ufs32(28) == 0 &&
                (tail == 0 || address != 0 || edit.group.span.ufs32(36) < tail) { continue }
            let end = Int(edit.group.span.ufs32(20))
            let map = Int(edit.group.span.ufs32(96))
            let first = n == 0 ? Int(summaryEnd) : 0
            var p = first & ~(frag - 1)
            while p < end {
                if p == backup { p = Int(data); continue }
                let byte = Int(edit.group[map + p / 8])
                let mask = (byte >> (p & 7)) & full
                if left != 0 && mask == full && p >= first && p + frag <= end {
                    left -= 1
                } else if tail != 0 && address == 0 && mask != 0 {
                    var pos = max(first, p)
                    while pos + tail <= min(p + frag, end) {
                        if (mask >> (pos - p)) & want == want {
                            address = n * fragmentsPerGroup + UInt64(pos)
                            break
                        }
                        pos += 1
                    }
                }
                if left == 0 && (tail == 0 || address != 0) { return address }
                p += frag
            }
        }
        return nil
    }

    private func allocate(_ ptr: UInt64, _ count: Int, _ edit: inout UFSChange, freeing: Bool = false) -> Bool {
        guard ptr > 0, count > 0, sector(ptr, length: UInt64(count) * fragmentSize) != nil,
              loadGroup(ptr / fragmentsPerGroup, &edit) else { return false }
        return edit.mark(Int(ptr % fragmentsPerGroup), count: count,
                         frag: Int(blockSize / fragmentSize), freeing: freeing)
    }

    // During the first pass a sentinel stands for a new pointer. It
    // never reaches disk. Changed indirect tables are copied bottom-up.
    private func take(_ count: Int, _ plan: inout UFSResize, _ edit: inout UFSChange) -> UInt64? {
        let frag = Int(blockSize / fragmentSize)
        if !plan.building {
            if count == frag { plan.reserve += 1 }
            else {
                guard plan.tail == 0 else { return nil }
                plan.tail = count
            }
            return .max
        }
        if count != frag {
            return allocate(plan.tailAddress, count, &edit) ? plan.tailAddress : nil
        }
        for _ in 0..<groups {
            let n = plan.group
            guard loadGroup(n, &edit) else { return nil }
            let end = Int(edit.group.span.ufs32(20))
            let map = Int(edit.group.span.ufs32(96))
            var p = max(plan.hint, n == 0 ? (Int(summaryEnd) + frag - 1) & ~(frag - 1) : 0)
            while p + frag <= end {
                if p == backup { p = Int(data); continue }
                let byte = Int(edit.group[map + p / 8])
                if ((byte >> (p & 7)) & ((1 << frag) - 1)) == (1 << frag) - 1 {
                    let address = n * fragmentsPerGroup + UInt64(p)
                    plan.hint = p + frag
                    return allocate(address, count, &edit) ? address : nil
                }
                p += frag
            }
            plan.group = (n + 1) % groups
            plan.hint = 0
        }
        return nil
    }

    private func fill(_ src: UInt64, from old: Int, to dst: UInt64, count: Int, at base: UInt64,
                      _ plan: inout UFSResize) -> Bool {
        let length = UInt64(count) * fragmentSize
        if src == dst && (base + length <= plan.old || plan.size <= plan.old) { return true }
        if base >= plan.writing.lowerBound && base + length <= plan.writing.upperBound { return true }
        guard let output = sector(dst, length: length) else { return false }
        var buffer = InlineArray<65536, UInt8>(repeating: 0)
        var bytes = buffer.mutableSpan._consumingExtracting(0..<Int(length))
        if src != 0 {
            let previous = min(length, UInt64(old) * fragmentSize)
            guard let input = sector(src, length: previous), base < plan.old else { return false }
            var part = bytes._mutatingExtracting(0..<Int(previous))
            guard device.read(input, into: &part) else { return false }
            let retain = Int(min(plan.old - base, previous))
            for i in retain..<Int(previous) { bytes[i] = 0 }
        }
        return device.write(output, from: bytes.span)
    }

    private func leaf(_ ptr: UInt64, at index: UInt64, _ plan: inout UFSResize,
                      _ edit: inout UFSChange) -> UInt64? {
        let base = index * blockSize
        let old = index < 12 ? extent(plan.old, Int(index)) : Int(blockSize / fragmentSize)
        if ptr != 0 {
            guard base < plan.old, old > 0 else { return nil }
            if !plan.building && !plan.retiring {
                guard allocated(ptr, UInt64(old) * fragmentSize, &edit),
                      plan.track(ptr, old) else { return nil }
            }
        }
        var updated: UInt64 = 0
        if base < plan.size && (ptr != 0 || plan.touched(base, base + blockSize)) {
            let count = index < 12 ? extent(plan.size, Int(index)) : Int(blockSize / fragmentSize)
            if ptr == 0 || count > old {
                guard let p = take(count, &plan, &edit) else { return nil }
                updated = p
            } else { updated = ptr }
            plan.live += UInt64(count)
            if plan.building && !fill(ptr, from: old, to: updated, count: count, at: base, &plan) { return nil }
        }
        if ptr != 0 {
            let kept = updated == 0 || updated != ptr ? 0 :
                (index < 12 ? extent(plan.size, Int(index)) : old)
            if kept < old {
                plan.releaseNeeded = true
                if plan.retiring && !allocate(ptr + UInt64(kept), old - kept, &edit, freeing: true) { return nil }
            }
        }
        return updated
    }

    // There are at most three recursive frames. Missing subtrees that
    // do not intersect a write stay holes regardless of logical length.
    private func tree(_ ptr: UInt64, first: UInt64, span: UInt64, _ plan: inout UFSResize,
                      _ edit: inout UFSChange) -> UInt64? {
        let begin = first * blockSize, end = (first + span) * blockSize
        if ptr == 0 && !plan.touched(begin, end) { return 0 }
        let frag = Int(blockSize / fragmentSize)
        if ptr != 0 {
            guard begin < plan.old else { return nil }
            if !plan.building && !plan.retiring {
                guard allocated(ptr, blockSize, &edit), plan.track(ptr, frag) else { return nil }
            }
        }
        let n = blockSize / 8
        let stride = span / n
        guard stride > 0 else { return nil }
        var storage = InlineArray<65536, UInt8>(repeating: 0)
        var table = storage.mutableSpan._consumingExtracting(0..<Int(blockSize))
        if ptr != 0 {
            guard let addr = sector(ptr, length: blockSize), device.read(addr, into: &table) else { return nil }
            plan.digest = table.span.ufsCRC(plan.digest)
        }
        var any = false, changed = false, had = false
        for i in 0..<Int(n) {
            let old = table.span.ufs64(i * 8)
            let index = first + UInt64(i) * stride
            if old != 0 { had = true }
            else if !plan.touched(index * blockSize, (index + stride) * blockSize) { continue }
            let result = stride == 1 ? leaf(old, at: index, &plan, &edit)
                : tree(old, first: index, span: stride, &plan, &edit)
            guard let updated = result else { return nil }
            if updated != 0 { any = true }
            if old != updated {
                changed = true
                table.putUFS(updated, i * 8, 8)
            }
        }
        guard ptr == 0 || had else { return nil }
        if any { plan.live += UInt64(frag) }
        if !changed { return ptr }
        if ptr != 0 {
            plan.releaseNeeded = true
            if plan.retiring && !allocate(ptr, frag, &edit, freeing: true) { return nil }
        }
        if !any { return 0 }
        guard let output = take(frag, &plan, &edit) else { return nil }
        if plan.building {
            guard let addr = sector(output, length: blockSize), device.write(addr, from: table.span) else { return nil }
        }
        return output
    }

    private func walk(_ file: UFSInode, _ image: inout MutableSpan<UInt8>, _ plan: inout UFSResize,
                      _ edit: inout UFSChange) -> Bool {
        var start: UInt64 = 12, span: UInt64 = 1
        for i in 0..<15 {
            let ptr = file.addresses[i]
            let result: UInt64?
            if i < 12 {
                result = leaf(ptr, at: UInt64(i), &plan, &edit)
            } else {
                span *= blockSize / 8
                result = tree(ptr, first: start, span: span, &plan, &edit)
                start += span
            }
            guard let next = result else { return false }
            if plan.building { image.putUFS(next, 112 + 8 * i, 8) }
        }
        return true
    }

    private func inspect(_ file: UFSInode, _ plan: inout UFSResize, _ edit: inout UFSChange) -> Bool {
        let n = blockSize / 8
        let maximum = (12 + n + n * n + n * n * n) * blockSize - 1
        guard plan.size <= maximum, plan.size <= edit.sb.span.ufs64(1328) else { return false }
        var sink = MutableSpan<UInt8>()
        while true {
            guard walk(file, &sink, &plan, &edit), plan.held * (fragmentSize / 512) == file.blocks else { return false }
            if plan.next == .max { break }
            plan.restart()
        }
        edit.retiringMap = plan.releaseNeeded ? plan.digest : nil
        edit.writing = plan.writing
        return true
    }

    private func canDrop(_ file: UFSInode, _ edit: inout UFSChange) -> Bool {
        if file.symlink && file.size < 120 { return file.blocks == 0 }
        var plan = UFSResize(file, size: 0, writing: 0..<0, group: file.inode / inodesPerGroup)
        return inspect(file, &plan, &edit)
    }

    // Validate all old references and reserve capacity before starting.
    // The data and replacement maps precede publication of the inode.
    private func resize(_ file: UFSInode, _ size: UInt64, _ image: inout MutableSpan<UInt8>,
                        _ edit: inout UFSChange, overwriting: Range<UInt64> = 0..<0) -> Bool {
        var plan = UFSResize(file, size: size, writing: overwriting, group: file.inode / inodesPerGroup)
        guard inspect(file, &plan, &edit),
              let tail = room(plan.reserve, tail: plan.tail, from: plan.owner, &edit) else { return false }
        plan.tailAddress = tail
        let expected = plan.live, digest = plan.digest
        plan.restart()
        plan.building = true
        guard begin(&edit), walk(file, &image, &plan, &edit), plan.digest == digest,
              plan.live == expected else { return false }
        image.putUFS(size, 16, 8)
        image.putUFS(expected * (fragmentSize / 512), 24, 8)
        return true
    }

    // Retire old storage only after the replacement inode is durable.
    // Re-read and check all old pointer tables before releasing anything.
    private func retire(_ file: UFSInode, _ image: Span<UInt8>, _ edit: inout UFSChange) -> Bool {
        guard let digest = edit.retiringMap else { return true }
        if file.symlink && file.size < 120 { return true }
        var plan = UFSResize(file, size: image.ufs64(16), writing: edit.writing, group: file.inode / inodesPerGroup)
        guard device.flush(), inspect(file, &plan, &edit), digest == plan.digest else { return false }
        plan.restart()
        plan.retiring = true
        var sink = MutableSpan<UInt8>()
        guard walk(file, &sink, &plan, &edit), plan.digest == digest else { return false }
        edit.retiringMap = nil
        return true
    }

    // A range entirely within an existing allocated file may also span
    // indirect blocks. Preflight every touched block before writing any.
    private func store(_ file: UFSInode, _ offset: UInt64, _ bytes: Span<UInt8>,
                       _ edit: inout UFSChange) -> Bool {
        if bytes.isEmpty { return true }
        let end = offset + UInt64(bytes.count)
        guard end <= file.size else { return false }
        var cache = Indirect()
        for i in (offset / blockSize)...((end - 1) / blockSize) {
            guard let addr = fileSector(file, block: i, cache: &cache), addr > start,
                  allocated((addr - start) / (fragmentSize / 512),
                            i < 12 ? min(blockSize, file.size - i * blockSize) : blockSize, &edit) else { return false }
        }
        guard begin(&edit) else { return false }
        var bounce = UFSSector(repeating: 0)
        var pos = 0
        while pos < bytes.count {
            let location = offset + UInt64(pos)
            let inside = location % blockSize
            guard let base = fileSector(file, block: location / blockSize, cache: &cache), base != 0 else { return false }
            let addr = base + inside / 512
            let skip = Int(inside % 512)
            let remaining = min(bytes.count - pos, Int(blockSize - inside))
            if skip == 0 && remaining >= 512 {
                // Preflight above checked every logical block. Join only
                // physically adjacent sectors within the device limit.
                var n = remaining & ~511
                let limit = min(bytes.count - pos, device.maxWriteBytes) & ~511
                while n < limit && (inside + UInt64(n)) % blockSize == 0 {
                    let next = (location + UInt64(n)) / blockSize
                    guard let sector = fileSector(file, block: next, cache: &cache) else { return false }
                    if sector != addr + UInt64(n / 512) { break }
                    n += min(limit - n, Int(blockSize))
                }
                guard device.write(addr, from: bytes.extracting(pos..<(pos + n))) else { return false }
                pos += n
            } else {
                let n = min(remaining, 512 - skip)
                var dst = bounce.mutableSpan
                guard device.read(addr, into: &dst) else { return false }
                for i in 0..<n { bounce[skip + i] = bytes[pos + i] }
                guard device.write(addr, from: bounce.span) else { return false }
                pos += n
            }
        }
        return true
    }

    // A deliberately narrow transaction input. The boot CPU validates both
    // mappings and copies both payloads before marking the volume dirty.
    // Nothing here owns a live user pointer or a mutable inode table entry.
    private struct PreparedSectorOverwrite {
        let inode: UInt64
        let blockSector: UInt64
        let sector: UInt64
        var image = InlineArray<256, UInt8>(repeating: 0)
        let count: UInt64
    }

    struct Overwrite {
        let file: UFSInode
        let offset: UInt64
        let count: UInt64
    }

    private func prepareSectorOverwrite(_ request: Overwrite,
                                        _ edit: inout UFSChange) -> PreparedSectorOverwrite? {
        let handle = request.file, offset = request.offset, count = request.count
        guard handle.regular, count > 0, count % 512 == 0, offset % 512 == 0,
              count <= blockSize - offset % blockSize else { return nil }
        var block = UFSSector(repeating: 0)
        guard let file = loadInode(handle, &block, &edit), file.regular,
              offset <= file.size, count <= file.size - offset else { return nil }
        let number = offset / blockSize
        var cache = Indirect()
        guard let base = fileSector(file, block: number, cache: &cache), base > start,
              allocated((base - start) / (fragmentSize / 512),
                        number < 12 ? min(blockSize, file.size - number * blockSize) : blockSize,
                        &edit) else { return nil }
        var plan = PreparedSectorOverwrite(inode: file.inode, blockSector: base,
                                           sector: base + offset % blockSize / 512, count: count)
        let slot = Int(file.inode % 2) * 256
        let inode = block.span.extracting(slot..<(slot + 256))
        for i in 0..<256 { plan.image[i] = inode[i] }
        return plan
    }

    // Validate allocation before accepting buffered data. Re-run all
    // checks when the dirty interval actually reaches the device.
    func canOverwrite(_ request: Overwrite) -> Bool {
        var edit = UFSChange()
        return loadSuper(&edit) && prepareSectorOverwrite(request, &edit) != nil
    }

    // Only unavailable permits a caller to use the ordinary write path.
    // Failed means the dirty transition may already have reached the disk.
    enum SectorPairResult: Equatable { case unavailable, committed, failed }

    // The coordinator checks all allocation metadata and owns one durable
    // dirty interval. No pointer, size or allocation can change. Every
    // participant must finish its data I/O before the first inode update.
    // Adjacent inodes share a sector and must be read-modify-written in order.
    typealias Overwrites = InlineArray<4, Overwrite?>
    typealias Sectors = InlineArray<4, UInt64>

    func overwriteBatch(leader: Int, first: Overwrite, now: UInt64,
                        gather: () -> Overwrites, transfer: (Sectors) -> Bool) -> SectorPairResult {
        var edit = UFSChange()
        guard loadSuper(&edit), let initial = prepareSectorOverwrite(first, &edit) else { return .unavailable }
        var plans = InlineArray<4, PreparedSectorOverwrite?>(repeating: nil)
        plans[leader] = initial
        var sectors = Sectors(repeating: 0)
        sectors[leader] = initial.sector
        // Concurrent arrivals have had the superblock and bitmap read time
        // to queue. No artificial delay in the one-writer case.
        let waiting = gather()
        for i in 0..<4 where i != leader {
            guard let request = waiting[i],
                  let plan = prepareSectorOverwrite(request, &edit) else { continue }
            var conflict = false
            for j in 0..<4 {
                guard let other = plans[j] else { continue }
                if other.inode == plan.inode || other.blockSector == plan.blockSector ||
                    (plan.sector < other.sector + other.count / 512 &&
                     other.sector < plan.sector + plan.count / 512) { conflict = true }
            }
            if !conflict {
                plans[i] = plan
                sectors[i] = plan.sector
            }
        }
        guard begin(&edit), transfer(sectors), device.flush() else { return .failed }
        for i in 0..<4 {
            guard let plan = plans[i] else { continue }
            guard saveInode(plan.inode, plan.image.span, now: now) else { return .failed }
        }
        return finish(&edit, now: now) ? .committed : .failed
    }

    // lio_listio must accept both jobs or leave both for ordinary service.
    func writeExistingSectorPair(_ left: UFSInode, offset leftOffset: UInt64,
                                 from leftBytes: Span<UInt8>, _ right: UFSInode,
                                 offset rightOffset: UInt64, from rightBytes: Span<UInt8>,
                                 now: UInt64) -> SectorPairResult {
        var edit = UFSChange()
        guard leftBytes.count == 512, rightBytes.count == 512, loadSuper(&edit),
              let first = prepareSectorOverwrite(.init(file: left, offset: leftOffset, count: 512), &edit),
              let second = prepareSectorOverwrite(.init(file: right, offset: rightOffset, count: 512), &edit),
              first.inode != second.inode, first.blockSector != second.blockSector,
              first.sector != second.sector else { return .unavailable }
        // A successful begin has durably published the dirty marker before
        // either payload can reach the device. Do not call finish on failure.
        guard begin(&edit),
              device.write(first.sector, from: leftBytes),
              device.write(second.sector, from: rightBytes),
              device.flush(),
              saveInode(first.inode, first.image.span, now: now),
              saveInode(second.inode, second.image.span, now: now)
        else { return .failed }
        return finish(&edit, now: now) ? .committed : .failed
    }

    private func update(_ handle: UFSInode, offset: UInt64, bytes: Span<UInt8>,
                        length: UInt64?, now: UInt64) -> Bool {
        var edit = UFSChange()
        var block = UFSSector(repeating: 0)
        guard handle.regular, offset <= UInt64.max - UInt64(bytes.count), loadSuper(&edit),
              let file = loadInode(handle, &block, &edit) else { return false }
        if bytes.isEmpty && length == nil { return true }
        let size = length ?? max(offset + UInt64(bytes.count), file.size)
        guard size <= edit.sb.span.ufs64(1328) else { return false }
        let slot = Int(file.inode % 2) * 256
        var data = block.mutableSpan._consumingExtracting(slot..<(slot + 256))
        let range = offset..<(offset + UInt64(bytes.count))
        var grow = size != file.size
        if grow && offset == file.size && offset > 0 && !bytes.isEmpty {
            // A contiguous append inside the allocated tail changes no
            // pointers or fragment counts. store() still validates the
            // extent and allocation bits before the first write.
            let block = (offset - 1) / blockSize
            if (size - 1) / blockSize == block && (block >= 12 ||
                extent(file.size, Int(block)) == extent(size, Int(block))) {
                var cache = Indirect()
                guard let addr = fileSector(file, block: block, cache: &cache) else { return false }
                if addr != 0 {
                    data.putUFS(size, 16, 8)
                    grow = false
                }
            }
        }
        if !grow && size == file.size {
            if bytes.isEmpty { return true }
            var cache = Indirect()
            for i in (offset / blockSize)...((range.upperBound - 1) / blockSize) {
                guard let ptr = fileSector(file, block: i, cache: &cache) else { return false }
                if ptr == 0 { grow = true; break }
            }
        }
        if grow && !resize(file, size, &data, &edit, overwriting: range) { return false }
        guard let proposed = UFSInode(file.inode, data.span, check: false),
              store(proposed, offset, bytes, &edit), saveGroup(&edit), (!grow && size == file.size) || device.flush(),
              saveInode(file.inode, data.span, now: now), retire(file, data.span, &edit) else { return false }
        return finish(&edit, now: now)
    }

    // A shared volume grant excludes allocation until the caller has
    // published its window. Validate the old tree and prove there are
    // enough whole blocks for every CPU even if all intervals fill up.
    // Even the smallest supported indirect table spans 2 MiB of data.
    // An aligned interval up to 512 KiB can need two tables at each
    // level and includes the old tail if it needs fragment promotion.
    func canAppend(_ handle: UFSInode, windows: Int, interval: UInt64 = 65536) -> Bool {
        var edit = UFSChange()
        var block = UFSSector(repeating: 0)
        guard windows > 0, windows <= 4, handle.regular, handle.size < UInt64(Int64.max),
              interval >= blockSize, interval <= 512 * 1024, interval.nonzeroBitCount == 1,
              loadSuper(&edit), let file = loadInode(handle, &block, &edit),
              file.size == handle.size else { return false }
        let end = (file.size | (interval - 1)) + 1
        guard end <= maximumFileSize else { return false }
        let owner = file.inode / inodesPerGroup
        var plan = UFSResize(file, size: end, writing: file.size..<end, group: owner)
        let perWindow = Int(interval / blockSize) + 6
        return inspect(file, &plan, &edit) && plan.reserve + (plan.tail == 0 ? 0 : 1) <= perWindow &&
            room(windows * perWindow, tail: 0, from: owner, &edit) != nil
    }

    func write(_ file: UFSInode, offset: UInt64, from bytes: Span<UInt8>, now: UInt64) -> Int? {
        update(file, offset: offset, bytes: bytes, length: nil, now: now) ? bytes.count : nil
    }

    func truncate(_ file: UFSInode, size: UInt64, now: UInt64) -> Bool {
        update(file, offset: 0, bytes: Span(), length: size, now: now)
    }

    func replace(_ file: UFSInode, from bytes: Span<UInt8>, now: UInt64) -> Bool {
        update(file, offset: 0, bytes: bytes, length: UInt64(bytes.count), now: now)
    }
}

extension UFS2 where Device: UFSWritableDevice {
    private struct Slot {
        var number: UInt64 = 0
        var sector: UInt64 = 0
        var link = 0
        var start = 0
        var end = 0
    }

    private func valid(_ name: Span<UInt8>) -> Bool {
        guard !name.isEmpty, name.count <= 255 else { return false }
        if name[0] == 46 && (name.count == 1 || (name.count == 2 && name[1] == 46)) { return false }
        for i in 0..<name.count where name[i] == 0 || name[i] == 47 { return false }
        return true
    }

    // Validate all records and reject duplicates before changing the
    // directory. If absent, return a free slot (number == 0) or a zero
    // sector when none of its records have enough slack.
    private func record(_ parent: UFSInode, _ name: Span<UInt8>) -> Slot? {
        var slot = Slot()
        let need = (name.count + 12) & ~3
        var block = InlineArray<65536, UInt8>(repeating: 0)
        var cache = Indirect()
        var base: UInt64 = 0
        for i in 0..<(parent.size / 512) {
            let within = i % (blockSize / 512)
            if within == 0 {
                guard let addr = fileSector(parent, block: i / (blockSize / 512), cache: &cache),
                      addr != 0 else { return nil }
                base = addr
                let count = Int(min(blockSize, parent.size - i * 512))
                var dst = block.mutableSpan._consumingExtracting(0..<count)
                guard device.read(addr, into: &dst) else { return nil }
            }
            let addr = base + within
            let begin = Int(within * 512)
            let p = block.span.extracting(begin..<(begin + 512))
            var off = 0
            while off < 512 {
                guard off <= 500 else { return nil }
                let end = off + Int(p.ufs16(off + 4))
                guard end >= off + 12, end <= 512, end % 4 == 0 else { return nil }
                var available = off
                let inode = p.ufs32(off)
                if inode != 0 {
                    let length = Int(p[off + 7])
                    guard inode >= 2, inode < groups * inodesPerGroup, length != 0, off + 8 + length < end,
                          p[off + 8 + length] == 0 else { return nil }
                    var same = length == name.count
                    for j in 0..<length {
                        let byte = p[off + 8 + j]
                        guard byte != 0 && byte != 47 else { return nil }
                        if same && byte != name[j] { same = false }
                    }
                    if same {
                        guard slot.number == 0 else { return nil }
                        slot = Slot(number: inode, sector: addr, link: off, start: off, end: end)
                    }
                    available += (length + 12) & ~3
                }
                if slot.sector == 0 && end - available >= need {
                    slot = Slot(sector: addr, link: off, start: available, end: end)
                }
                off = end
            }
        }
        return slot
    }

    // newfs only initializes a prefix of each inode table. As in
    // ffs_nodealloccg, write and flush the next whole inode block before
    // advancing cg_initediblk. Never clear an allocated slot.
    private func initializeInodes(_ n: UInt64, at first: Int, _ edit: inout UFSChange) -> Bool {
        let count = Int(blockSize / 256)
        guard first % count == 0, first + count <= inodesPerGroup else { return false }
        let map = Int(edit.group.span.ufs32(92))
        let base = n * inodesPerGroup + UInt64(first)
        var block = InlineArray<65536, UInt8>(repeating: 0)
        var data = block.mutableSpan._consumingExtracting(0..<Int(blockSize))
        for i in 0..<count {
            guard !edit.group.span.ufsBit(map, first + i) else { return false }
            // Seed unused slots with a nonzero generation, incremented on
            // every claim. These are local stale-handle checks, not NFS IDs.
            let generation = (fsid &+ base &+ UInt64(i)) & 0xffff_ffff
            data.putUFS(max(generation, 1), i * 256 + 80)
        }
        guard begin(&edit), device.write(inodeSector(base), from: data.span), device.flush() else { return false }
        var cg = edit.group.mutableSpan
        cg.putUFS(UInt64(first + count), 120)
        return true
    }

    private func claim(_ parent: UFSInode, _ edit: inout UFSChange) -> UInt64? {
        for delta in 0..<groups {
            let n = (parent.inode / inodesPerGroup + delta) % groups
            guard loadGroup(n, &edit) else { return nil }
            let initialized = Int(edit.group.span.ufs32(120))
            let map = Int(edit.group.span.ufs32(92))
            if edit.group.span.ufs32(32) == 0 { continue }
            for i in 0..<Int(inodesPerGroup) where !edit.group.span.ufsBit(map, i) {
                let number = n * inodesPerGroup + UInt64(i)
                guard number > 2, i < initialized || (i == initialized && initializeInodes(n, at: i, &edit)),
                      edit.adjust(2, -1) else { return nil }
                var cg = edit.group.mutableSpan
                cg.setUFSBit(map, i, true)
                return number
            }
        }
        return nil
    }

    private func appendSlot(_ parent: UFSInode, _ image: inout MutableSpan<UInt8>,
                            _ edit: inout UFSChange, now: UInt64) -> Slot? {
        guard parent.size <= 0x7fffffff - 512 else { return nil }
        let size = parent.size + 512
        guard resize(parent, size, &image, &edit),
              let next = UFSInode(parent.inode, image.span, check: false) else { return nil }
        var cache = Indirect()
        guard let base = fileSector(next, block: parent.size / blockSize, cache: &cache), base != 0 else { return nil }
        let addr = base + parent.size % blockSize / 512
        var empty = UFSSector(repeating: 0)
        empty[5] = 2 // d_reclen = DIRBLKSIZ
        guard device.write(addr, from: empty.span), saveGroup(&edit), device.flush(),
              saveInode(parent.inode, image.span, now: now), retire(parent, image.span, &edit),
              finish(&edit, now: now), loadSuper(&edit) else { return nil }
        edit.current = nil
        return Slot(sector: addr, link: 0, start: 0, end: 512)
    }

    func create(_ directory: UFSInode, _ name: Span<UInt8>, mode: UInt64,
                uid: UInt64, gid: UInt64, now: UInt64) -> UFSInode? {
        make(directory, name, mode: mode, uid: uid, gid: gid, now: now, folder: false)
    }

    func mkdir(_ directory: UFSInode, _ name: Span<UInt8>, mode: UInt64,
               uid: UInt64, gid: UInt64, now: UInt64) -> UFSInode? {
        make(directory, name, mode: mode, uid: uid, gid: gid, now: now, folder: true)
    }

    func symlink(_ directory: UFSInode, _ name: Span<UInt8>, target: Span<UInt8>,
                 uid: UInt64, gid: UInt64, now: UInt64) -> UFSInode? {
        guard !target.isEmpty, target.count < 1024 else { return nil }
        for i in 0..<target.count where target[i] == 0 { return nil }
        return make(directory, name, mode: 0o777, uid: uid, gid: gid, now: now, folder: false, target: target)
    }

    func setattr(_ handle: UFSInode, mode: UInt64?, uid: UInt64?, gid: UInt64?, now: UInt64) -> Bool {
        var edit = UFSChange()
        var inode = UFSSector(repeating: 0)
        guard mode ?? 0 <= 0o7777, uid ?? 0 <= UInt32.max, gid ?? 0 <= UInt32.max,
              loadSuper(&edit), let file = loadInode(handle, &inode, &edit),
              file.regular || file.directory || file.symlink else { return false }
        let offset = Int(file.inode % 2) * 256
        var image = inode.mutableSpan._consumingExtracting(offset..<(offset + 256))
        if let mode { image.putUFS((file.mode & 0o170000) | mode, 0, 2) }
        if let uid { image.putUFS(uid, 4) }
        if let gid { image.putUFS(gid, 8) }
        return begin(&edit) && saveInode(file.inode, image.span, now: now, touch: false)
            && finish(&edit, now: now)
    }

    func setTimes(_ handle: UFSInode, access: (UInt64, UInt64)?, modified: (UInt64, UInt64)?,
                  now: (UInt64, UInt64)) -> Bool {
        var edit = UFSChange()
        var inode = UFSSector(repeating: 0)
        guard access?.1 ?? 0 < 1_000_000_000, modified?.1 ?? 0 < 1_000_000_000, now.1 < 1_000_000_000,
              loadSuper(&edit), let file = loadInode(handle, &inode, &edit),
              file.regular || file.directory || file.symlink else { return false }
        if access == nil && modified == nil { return true }
        let offset = Int(file.inode % 2) * 256
        var image = inode.mutableSpan._consumingExtracting(offset..<(offset + 256))
        if let access {
            image.putUFS(access.0, 32, 8)
            image.putUFS(access.1, 68)
        }
        if let modified {
            image.putUFS(modified.0, 40, 8)
            image.putUFS(modified.1, 64)
            // FreeBSD's setutimes moves birthtime back when an archive
            // restores an older mtime. Seconds are signed time_t bit patterns.
            let birth = image.span.ufs64(56)
            if Int64(bitPattern: modified.0) < Int64(bitPattern: birth)
                || (modified.0 == birth && modified.1 < image.span.ufs32(76)) {
                image.putUFS(modified.0, 56, 8)
                image.putUFS(modified.1, 76)
            }
        }
        return begin(&edit) && saveInode(file.inode, image.span, now: now.0, touch: false, changeNanos: now.1)
            && finish(&edit, now: now.0)
    }

    // Persist the new link count before exposing the extra name. A
    // failed or interrupted metadata write leaves fsck required.
    func link(_ handle: UFSInode, in directory: UFSInode, _ name: Span<UInt8>, now: UInt64) -> Bool {
        var edit = UFSChange()
        var inode = UFSSector(repeating: 0), child = UFSSector(repeating: 0)
        guard valid(name), directory.directory, loadSuper(&edit),
              let parent = loadInode(directory, &inode, &edit),
              let file = loadInode(handle, &child, &edit), file.regular, file.links < 32767,
              var slot = record(parent, name), slot.number == 0 else { return false }
        let pos = Int(parent.inode % 2) * 256, index = Int(file.inode % 2) * 256
        var image = inode.mutableSpan._consumingExtracting(pos..<(pos + 256))
        var target = child.mutableSpan._consumingExtracting(index..<(index + 256))
        if slot.sector == 0 {
            guard let extra = appendSlot(parent, &image, &edit, now: now) else { return false }
            slot = extra
        }
        var block = UFSSector(repeating: 0)
        var dir = block.mutableSpan
        guard allocated((slot.sector - start) / (fragmentSize / 512), 512, &edit),
              device.read(slot.sector, into: &dir) else { return false }
        stage(slot, file.inode, name, type: 8, &dir)
        target.putUFS(file.links + 1, 2, 2)
        return begin(&edit) && saveInode(file.inode, target.span, now: now, touch: false)
            && device.flush() && device.write(slot.sector, from: dir.span)
            && saveInode(parent.inode, image.span, now: now) && finish(&edit, now: now)
    }

    private func writeTarget(_ target: Span<UInt8>, ptr: UInt64, image: inout MutableSpan<UInt8>,
                             _ edit: inout UFSChange) -> Bool {
        image.putUFS(UInt64(target.count), 16, 8)
        if target.count < 120 {
            for i in 0..<target.count { image[112 + i] = target[i] }
            return true
        }
        let count = (target.count + Int(fragmentSize) - 1) / Int(fragmentSize)
        let extent = UInt64(count) * fragmentSize
        guard allocate(ptr, count, &edit),
              let addr = sector(ptr, length: extent), begin(&edit) else { return false }
        var bytes = InlineArray<65536, UInt8>(repeating: 0)
        for i in 0..<target.count { bytes[i] = target[i] }
        image.putUFS(extent / 512, 24, 8)
        image.putUFS(ptr, 112, 8)
        return device.write(addr, from: bytes.span.extracting(0..<Int(extent)))
    }

    private func stage(_ slot: Slot, _ number: UInt64, _ name: Span<UInt8>, type: UInt8,
                       _ dir: inout MutableSpan<UInt8>) {
        if slot.link != slot.start { dir.putUFS(UInt64(slot.start - slot.link), slot.link + 4, 2) }
        dir.putUFS(number, slot.start)
        dir.putUFS(UInt64(slot.end - slot.start), slot.start + 4, 2)
        dir[slot.start + 6] = type
        dir[slot.start + 7] = UInt8(name.count)
        for i in 0..<name.count { dir[slot.start + 8 + i] = name[i] }
        for i in (slot.start + 8 + name.count)..<slot.end { dir[i] = 0 }
    }

    private func make(_ directory: UFSInode, _ name: Span<UInt8>, mode: UInt64, uid: UInt64,
                      gid: UInt64, now: UInt64, folder: Bool, target: Span<UInt8> = Span()) -> UFSInode? {
        let kind: UInt64 = folder ? 0o040000 : target.isEmpty ? 0o100000 : 0o120000
        guard valid(name), directory.directory, uid <= UInt32.max, gid <= UInt32.max,
              mode & ~0o7777 == 0 || mode & ~0o7777 == kind else { return nil }
        var edit = UFSChange()
        var inode = UFSSector(repeating: 0)
        guard loadSuper(&edit), let parent = loadInode(directory, &inode, &edit),
              !folder || parent.links < 32767, var slot = record(parent, name), slot.number == 0 else { return nil }
        let index = Int(parent.inode % 2) * 256
        var image = inode.mutableSpan._consumingExtracting(index..<(index + 256))
        if slot.sector == 0 {
            guard let extra = appendSlot(parent, &image, &edit, now: now) else { return nil }
            slot = extra
        }
        let storage = folder ? 1 : target.count < 120 ? 0 : (target.count + Int(fragmentSize) - 1) / Int(fragmentSize)
        guard allocated((slot.sector - start) / (fragmentSize / 512), 512, &edit),
              let ptr = room(0, tail: storage, from: parent.inode / inodesPerGroup, &edit),
              let number = claim(parent, &edit) else { return nil }
        var block = UFSSector(repeating: 0)
        var dst = block.mutableSpan
        guard device.read(inodeSector(number), into: &dst) else { return nil }
        let pos = Int(number % 2) * 256
        guard block.span.ufs16(pos) == 0 else { return nil }
        let generation = max(1, (block.span.ufs32(pos + 80) + 1) & 0xffff_ffff)
        var fresh = InlineArray<256, UInt8>(repeating: 0)
        var child = fresh.mutableSpan
        child.putUFS(kind | mode, 0, 2)
        child.putUFS(folder ? 2 : 1, 2, 2)
        child.putUFS(uid, 4)
        child.putUFS(gid, 8)
        child.putUFS(now, 32, 8)
        child.putUFS(now, 56, 8)
        child.putUFS(generation, 80)
        if !target.isEmpty {
            guard writeTarget(target, ptr: ptr, image: &child, &edit) else { return nil }
        } else if folder {
            // Count this directory in the inode's group before switching
            // to the (possibly different) group providing its storage.
            let depth = image.span.ufs32(240)
            guard depth < UInt32.max, edit.adjust(0, 1), allocate(ptr, 1, &edit),
                  let addr = sector(ptr, length: fragmentSize), begin(&edit),
                  initializeDirectory(addr, number, parent.inode) else { return nil }
            child.putUFS(512, 16, 8)
            child.putUFS(fragmentSize / 512, 24, 8)
            child.putUFS(ptr, 112, 8)
            child.putUFS(depth + 1, 240)
            image.putUFS(parent.links + 1, 2, 2)
        }
        var dir = block.mutableSpan
        guard device.read(slot.sector, into: &dir) else { return nil }
        stage(slot, number, name, type: folder ? 4 : target.isEmpty ? 8 : 10, &dir)
        guard saveGroup(&edit), saveInode(number, fresh.span, now: now), device.flush(),
              device.write(slot.sector, from: dir.span), saveInode(parent.inode, image.span, now: now),
              finish(&edit, now: now) else { return nil }
        return stat(number)
    }

    private func initializeDirectory(_ addr: UInt64, _ number: UInt64, _ parent: UInt64) -> Bool {
        var buffer = InlineArray<65536, UInt8>(repeating: 0)
        var dir = buffer.mutableSpan._consumingExtracting(0..<Int(fragmentSize))
        stage(Slot(end: 12), number, ".".utf8Span.span, type: 4, &dir)
        stage(Slot(link: 12, start: 12, end: 512), parent, "..".utf8Span.span, type: 4, &dir)
        return device.write(addr, from: dir.span)
    }

    private func empty(_ child: UFSInode, parent: UFSInode) -> Bool {
        var dot = false, dotdot = false, other = false
        guard child.links == 2, parent.links > 2, child.inode != parent.inode,
              visit(child, { name, number in
                  if name.count == 1 && name[0] == 46 && number == child.inode && !dot {
                      dot = true
                  } else if name.count == 2 && name[0] == 46 && name[1] == 46 && number == parent.inode && !dotdot {
                      dotdot = true
                  } else { other = true }
                  return !other
              }) else { return false }
        return dot && dotdot && !other
    }

    // Unlink the name first, then retire storage. The caller must keep
    // open-file references alive separately or defer last-link deletion.
    private func drop(_ file: UFSInode, _ image: inout MutableSpan<UInt8>,
                      _ edit: inout UFSChange, now: UInt64) -> Bool {
        if !file.directory && file.links > 1 {
            image.putUFS(file.links - 1, 2, 2)
            return saveInode(file.inode, image.span, now: now, touch: false)
        }
        image.update(repeating: 0)
        image.putUFS(file.generation, 80)
        guard saveInode(file.inode, image.span, now: now),
              retire(file, image.span, &edit), loadGroup(file.inode / inodesPerGroup, &edit),
              edit.adjust(2, 1), !file.directory || edit.adjust(0, -1) else { return false }
        var cg = edit.group.mutableSpan
        cg.setUFSBit(Int(cg.span.ufs32(92)), Int(file.inode % inodesPerGroup), false)
        return true
    }

    func remove(_ directory: UFSInode, _ name: Span<UInt8>, now: UInt64) -> Bool {
        unlink(directory, name, folder: false, now: now)
    }

    func rmdir(_ directory: UFSInode, _ name: Span<UInt8>, now: UInt64) -> Bool {
        unlink(directory, name, folder: true, now: now)
    }

    private func unlink(_ directory: UFSInode, _ name: Span<UInt8>, folder: Bool, now: UInt64) -> Bool {
        var edit = UFSChange()
        var inode = UFSSector(repeating: 0), target = UFSSector(repeating: 0)
        guard valid(name), directory.directory, loadSuper(&edit), let parent = loadInode(directory, &inode, &edit),
              let slot = record(parent, name), slot.number > 2,
              allocated((slot.sector - start) / (fragmentSize / 512), 512, &edit),
              let handle = stat(slot.number), let file = loadInode(handle, &target, &edit),
              folder ? file.directory && empty(file, parent: parent) : (file.regular || file.symlink),
              (!folder && file.links > 1) || canDrop(file, &edit) else { return false }
        let pos = Int(parent.inode % 2) * 256, start = Int(file.inode % 2) * 256
        var image = inode.mutableSpan._consumingExtracting(pos..<(pos + 256))
        var child = target.mutableSpan._consumingExtracting(start..<(start + 256))
        if folder { image.putUFS(parent.links - 1, 2, 2) }
        var block = UFSSector(repeating: 0)
        var dir = block.mutableSpan
        guard device.read(slot.sector, into: &dir) else { return false }
        stage(slot, 0, Span(), type: 0, &dir)
        return begin(&edit) && device.write(slot.sector, from: dir.span)
            && saveInode(parent.inode, image.span, now: now) && device.flush()
            && drop(file, &child, &edit, now: now) && finish(&edit, now: now)
    }

    func rename(_ directory: UFSInode, _ old: Span<UInt8>, to new: Span<UInt8>, now: UInt64) -> Bool {
        rename(directory, old, into: directory, to: new, now: now)
    }

    // A directory must not become its own descendant. Require a chain
    // all the way to ROOTINO and reject a cycle in malformed media.
    private func moveAllowed(_ file: UFSInode, into destination: UFSInode) -> Bool {
        var current = destination
        var checkpoint = current.inode
        var span: UInt64 = 1
        var steps: UInt64 = 0
        while current.inode != 2 {
            guard current.inode != file.inode,
                  let parent = lookup(current, "..".utf8Span.span), parent.directory,
                  parent.inode != checkpoint else { return false }
            current = parent
            steps += 1
            if steps == span {
                checkpoint = current.inode
                steps = 0
                span *= 2
            }
        }
        return true
    }

    // Publish the replacement before retiring its predecessor. A power
    // loss between sectors leaves at least one name and requires fsck.
    func rename(_ directory: UFSInode, _ old: Span<UInt8>, into destination: UFSInode,
                to new: Span<UInt8>, now: UInt64) -> Bool {
        var edit = UFSChange()
        var inode = UFSSector(repeating: 0), other = UFSSector(repeating: 0)
        var source = UFSSector(repeating: 0), target = UFSSector(repeating: 0)
        guard valid(old), valid(new), directory.directory, destination.directory, loadSuper(&edit),
              let parent = loadInode(directory, &inode, &edit), let dest = loadInode(destination, &other, &edit),
              var from = record(parent, old), from.number > 2, var to = record(dest, new),
              let handle = stat(from.number), handle.regular || handle.symlink || handle.directory,
              let file = loadInode(handle, &source, &edit) else { return false }
        if to.number == file.inode { return true }
        let same = parent.inode == dest.inode
        let pos = Int(dest.inode % 2) * 256
        var image = other.mutableSpan._consumingExtracting(pos..<(pos + 256))
        var prior: UFSInode?
        var backlink: Slot?
        if file.directory {
            guard parent.links > 2, file.links >= 2,
                  lookup(file, ".".utf8Span.span)?.inode == file.inode,
                  let link = record(file, "..".utf8Span.span), link.number == parent.inode else { return false }
            if !same {
                guard to.number != 0 || dest.links < 32767, image.span.ufs32(240) < UInt32.max,
                      moveAllowed(file, into: dest) else { return false }
                backlink = link
            }
        }
        if to.number != 0 {
            guard to.number > 2, let existing = stat(to.number),
                  let victim = loadInode(existing, &target, &edit),
                  file.directory ? victim.directory && empty(victim, parent: dest)
                                 : (victim.regular || victim.symlink),
                  (!file.directory && victim.links > 1) || canDrop(victim, &edit) else { return false }
            prior = victim
        } else if same && from.end - from.start >= new.count + 9 {
            to = from
        } else if to.sector == 0 {
            // Growing a directory can relocate the sector containing old.
            guard let extra = appendSlot(dest, &image, &edit, now: now) else { return false }
            if same {
                guard let grown = stat(parent.inode), let moved = record(grown, old),
                      moved.number == from.number else { return false }
                from = moved
            }
            to = extra
        }
        guard allocated((from.sector - start) / (fragmentSize / 512), 512, &edit),
              allocated((to.sector - start) / (fragmentSize / 512), 512, &edit) else { return false }
        var block = UFSSector(repeating: 0)
        var dir = block.mutableSpan
        guard device.read(to.sector, into: &dir) else { return false }
        if !same && from.sector == to.sector { return false }
        let index = Int(file.inode % 2) * 256
        let parentSlot = Int(parent.inode % 2) * 256
        if let link = backlink {
            guard link.sector != from.sector, link.sector != to.sector,
                  allocated((link.sector - start) / (fragmentSize / 512), 512, &edit) else { return false }
            var child = source.mutableSpan
            child.putUFS(image.span.ufs32(240) + 1, index + 240)
            var original = inode.mutableSpan
            original.putUFS(parent.links - 1, parentSlot + 2, 2)
            if prior == nil { image.putUFS(dest.links + 1, 2, 2) }
        } else if file.directory && prior != nil {
            image.putUFS(dest.links - 1, 2, 2)
        }
        stage(to, file.inode, new, type: file.directory ? 4 : file.symlink ? 10 : 8, &dir)
        if from.sector != to.sector {
            guard begin(&edit), device.write(to.sector, from: dir.span), device.flush() else { return false }
            if let link = backlink {
                guard device.read(link.sector, into: &dir), dir.span.ufs32(link.start) == parent.inode else { return false }
                dir.putUFS(dest.inode, link.start)
                guard device.write(link.sector, from: dir.span) else { return false }
            }
            guard device.read(from.sector, into: &dir) else { return false }
        }
        if from.sector != to.sector || from.start != to.start {
            stage(from, 0, Span(), type: 0, &dir)
        }
        guard begin(&edit), device.write(from.sector, from: dir.span),
              saveInode(file.inode, source.span.extracting(index..<(index + 256)), now: now, touch: false),
              saveInode(dest.inode, image.span, now: now) else { return false }
        if !same {
            guard saveInode(parent.inode, inode.span.extracting(parentSlot..<(parentSlot + 256)), now: now)
            else { return false }
        }
        if let victim = prior {
            let pos = Int(victim.inode % 2) * 256
            var child = target.mutableSpan._consumingExtracting(pos..<(pos + 256))
            guard device.flush(), drop(victim, &child, &edit, now: now) else { return false }
        }
        return finish(&edit, now: now)
    }
}
