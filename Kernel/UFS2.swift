// Read-only FreeBSD UFS2. Device addresses are 512-byte sectors. Filesystem
// pointers count fragments relative to the start of the selected partition.
protocol UFSBlockDevice {
    var sectors: UInt64 { get }
    func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool
}

private typealias UFSSector = InlineArray<512, UInt8>

private extension Span where Element == UInt8 {
    func ufs16(_ i: Int) -> UInt64 {
        UInt64(self[i]) | UInt64(self[i + 1]) << 8
    }
    func ufs32(_ i: Int) -> UInt64 {
        ufs16(i) | ufs16(i + 2) << 16
    }
    func ufs64(_ i: Int) -> UInt64 {
        ufs32(i) | ufs32(i + 4) << 32
    }

    // ffs_calc_sbhash and ffs_verify_dinode_ckhash use CRC-32C with
    // an all-ones seed, no final complement and a zeroed check field.
    func ufsCRC(_ initial: UInt32 = .max, zero: Int = -4, polynomial: UInt32 = 0x82f63b78) -> UInt32 {
        var crc = initial
        for i in 0..<count {
            if i < zero || i >= zero + 4 { crc ^= UInt32(self[i]) }
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : polynomial) }
        }
        return crc
    }
}

struct UFSInode {
    let inode, mode, links, uid, gid, size, blocks, mtime: UInt64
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
        mtime = bytes.ufs64(40)
        guard links > 0, mode & 0o170000 != 0,
              !directory || (size >= 512 && size <= 0x7fffffff && size % 512 == 0),
              !symlink || (size > 0 && size < 1024) else { return nil }
        for i in 0..<15 { addresses[i] = bytes.ufs64(112 + 8 * i) }
    }
}

struct UFS2<Device: UFSBlockDevice> {
    private let device: Device
    let start, blockSize, fragmentSize, fragments: UInt64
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
        checkInodes = checks & 4 != 0
        blockSize = bytes.ufs32(48)
        fragmentSize = bytes.ufs32(52)
        let frag = bytes.ufs32(56)
        guard blockSize >= 4096, blockSize <= 65536, blockSize.nonzeroBitCount == 1,
              fragmentSize >= 512, fragmentSize.nonzeroBitCount == 1,
              frag >= 1, frag <= 8, frag * fragmentSize == blockSize,
              bytes.ufs32(116) == blockSize / 8, bytes.ufs32(120) == blockSize / 256,
              bytes.ufs32(100) == UInt64(fragmentSize.trailingZeroBitCount - 9) else { return nil }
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
        guard directory.directory else { return false }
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
        guard name.count > 0, name.count <= 255 else { return nil }
        var found: UInt64 = 0
        guard visit(directory, { entry, number in
            guard entry.count == name.count else { return true }
            for i in 0..<name.count where entry[i] != name[i] { return true }
            found = number
            return false
        }), found != 0 else { return nil }
        return stat(found)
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
