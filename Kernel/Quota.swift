#if PACKAGES
// FreeBSD 15.2 ufs/ufs/quota.h. The syscall's field width is independent
// of the on-disk width. Only the 64-bit disk format uses network byte order.
struct DataQuota {
    struct Record {
        var fields = InlineArray<8, UInt64>(repeating: 0)

        init() {}
        init(_ data: Span<UInt8>, network: Bool = false) {
            let width = data.count / 8
            for i in 0..<8 {
                var value: UInt64 = 0
                for j in 0..<width {
                    let shift = (network ? width - j - 1 : j) * 8
                    value |= UInt64(data[i * width + j]) << shift
                }
                if width == 4 && i >= 6 {
                    value = UInt64(bitPattern: Int64(Int32(truncatingIfNeeded: value)))
                }
                fields[i] = value
            }
        }

        func encode(_ data: inout MutableSpan<UInt8>, network: Bool = false, size: Int? = nil) {
            let width = (size ?? data.count) / 8
            for i in 0..<8 {
                // CLIP32 in UFS compares the two signed time fields as
                // int64_t. Preserve negative times through the narrow ABI.
                let clipped = i >= 6 && Int64(bitPattern: fields[i]) < 0
                    ? fields[i] : min(fields[i], UInt64(UInt32.max))
                let value = width == 4 ? clipped : fields[i]
                data.put(i * width, network ? value.byteSwapped : value, width: width)
            }
        }

        // Keep SETQUOTA and SETUSE disjoint. ID zero also configures the
        // default grace periods for the next activation of this file.
        mutating func set(_ new: Record, usage: Bool, id: UInt64, file: DataQuota) {
            for n in 0..<2 {
                let base = 3 * n
                let old = fields[base + 1]
                let before = fields[base + 2]
                if usage {
                    fields[base + 2] = new.fields[base + 2]
                } else {
                    fields[base] = new.fields[base]
                    fields[base + 1] = new.fields[base + 1]
                    if id == 0 { fields[n + 6] = new.fields[n + 6] }
                }
                let soft = fields[base + 1]
                if soft > 0 && fields[base + 2] >= soft && (old == 0 || before < old) {
                    fields[n + 6] = file.deadline(n)
                }
            }
        }

        mutating func adjust(blocks: Int, inodes: Int, privileged: Bool, file: DataQuota) -> Bool {
            for n in 0..<2 {
                let base = 3 * n
                let delta = n == 0 ? blocks : inodes
                let current = fields[base + 2]
                if delta <= 0 {
                    fields[base + 2] = current - min(current, UInt64(-delta))
                    continue
                }
                let (next, overflow) = current.addingReportingOverflow(UInt64(delta))
                if overflow || (file.size == 32 && next > UInt32.max) { return false }
                if !privileged {
                    let hard = fields[base], soft = fields[base + 1]
                    if hard > 0 && next >= hard { return false }
                    if soft > 0 && next >= soft {
                        if current < soft { fields[n + 6] = file.deadline(n) }
                        else if Int64(bitPattern: fields[n + 6]) < Int64(bitPattern: DataQuota.now) { return false }
                    }
                }
                fields[base + 2] = next
            }
            return true
        }
    }

    // The two types are checked together before the inode changes. No
    // charge is published if either check or the data allocation fails.
    struct Change {
        let offset: Int
        var record: Record
    }
    typealias Changes = InlineArray<2, Change?>

    let index: Int
    let size: Int
    var blockGrace: UInt64 = 604800
    var inodeGrace: UInt64 = 604800
    static var now: UInt64 { FileTime.now?.seconds ?? 0 }

    func deadline(_ n: Int) -> UInt64 {
        min(UInt64(Int64.max), Self.now &+ (n == 0 ? blockGrace : inodeGrace))
    }

    static func wide(_ header: Span<UInt8>) -> Bool {
        header.count == 64 && header.littleWord(at: 0) == 0x0034_3641_544f_5551 &&
            header.littleWord(at: 8) == 0x4000_0000_0411_0820 &&
            header[16] == 0 && header[17] == 0 && header[18] == 0 && header[19] == 64
    }

    func offset(_ id: UInt64) -> Int { (Int(id) + (size == 64 ? 1 : 0)) * size }
    static func blocks(_ size: Int) -> Int { (size + 511) / 512 }
}
#endif
