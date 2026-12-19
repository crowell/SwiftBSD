// Opaque FreeBSD extended attributes for volatile inodes. The 8 KiB per inode
// budget includes names and record headers. No user input supplies record
// offsets. All lengths below are written by replace() after a capacity check.
struct ExtendedAttributes {
    enum Operation {
        case get, set, delete, list
        var changes: Bool { self == .set || self == .delete }
    }

    // Each record contains namespace, name length, little-endian value
    // length, then the name and value verbatim (no trailing NUL).
    // A flat buffer avoids materializing a large temporary array on the
    // kernel stack when initializing the shared filesystem table.
    private static let capacity = 8192
    #if XFCE || NATIVE_DISK
    private var bytes = InlineArray<1097728, UInt8>(repeating: 0) // (128 + 6) * 8192
    private var used = InlineArray<134, Int>(repeating: 0)
    #else
    private var bytes = InlineArray<311296, UInt8>(repeating: 0) // (32 + 6) * 8192
    private var used = InlineArray<38, Int>(repeating: 0)
    #endif

    // Reserve slots for the writable roots (-6...-1), then map volatile
    // inode indices contiguously, skipping the persistent volume's range.
    private static func slot(_ index: Int) -> Int {
        #if STORAGE
        if index >= DataVolume.slots.upperBound { return 6 + index - DataVolume.slots.count }
        #endif
        return 6 + index
    }

    // Match the same inode lifetime and mount boundary as named attributes.
    // Keep validated ACLs separate from untyped extattr payloads.
    struct Lists {
        var access = FileACL()
        var defaults = FileACL()
    }
    #if PACKAGES && XFCE
    // ACLs follow the inode. Opaque attributes use the existing 134
    // buffers, claimed on first write and released with the final entry.
    private var lists = InlineArray<1542, Lists>(repeating: Lists())
    private var buffers = InlineArray<1542, UInt8>(repeating: 0)
    #elseif XFCE || NATIVE_DISK
    private var lists = InlineArray<134, Lists>(repeating: Lists())
    #else
    private var lists = InlineArray<38, Lists>(repeating: Lists())
    #endif

    subscript(acl index: Int) -> Lists {
        get { lists[Self.slot(index)] }
        set { lists[Self.slot(index)] = newValue }
    }

    mutating func clear(_ index: Int) {
        let inode = Self.slot(index)
        lists[inode] = Lists()
        #if PACKAGES && XFCE
        let slot = Int(buffers[inode]) - 1
        guard slot >= 0 else { return }
        buffers[inode] = 0
        #else
        let slot = inode
        #endif
        let base = slot * Self.capacity
        for i in 0..<used[slot] { bytes[base + i] = 0 }
        used[slot] = 0
    }

    private func next(_ i: Int) -> Int {
        i + 4 + Int(bytes[i + 1]) + Int(bytes[i + 2]) + (Int(bytes[i + 3]) << 8)
    }

    private func find(_ region: Range<Int>, _ namespace: UInt8, _ name: Span<UInt8>) -> Range<Int> {
        var i = region.lowerBound
        while i < region.upperBound {
            let end = next(i)
            if bytes[i] == namespace, Int(bytes[i + 1]) == name.count {
                var j = 0
                while j < name.count && bytes[i + 4 + j] == name[j] { j += 1 }
                if j == name.count { return i..<end }
            }
            i = end
        }
        return region.upperBound..<region.upperBound
    }

    private mutating func resize(_ slot: Int, _ old: Range<Int>, to size: Int) {
        let end = slot * Self.capacity + used[slot]
        let delta = size - old.count
        if delta > 0 {
            var i = end
            while i > old.upperBound {
                i -= 1
                bytes[i + delta] = bytes[i]
            }
        } else if delta < 0 {
            for i in old.upperBound..<end { bytes[i + delta] = bytes[i] }
            for i in (end + delta)..<end { bytes[i] = 0 }
        }
        used[slot] += delta
    }

    private mutating func replace(_ slot: Int, _ old: Range<Int>, _ namespace: UInt8, _ name: Span<UInt8>,
                                  _ value: Span<UInt8>) {
        // FreeBSD tmpfs inserts at the head, even on replacement.
        let i = slot * Self.capacity
        if !old.isEmpty { resize(slot, old, to: 0) }
        resize(slot, i..<i, to: 4 + name.count + value.count)
        bytes[i] = namespace
        bytes[i + 1] = UInt8(name.count)
        bytes[i + 2] = UInt8(truncatingIfNeeded: value.count)
        bytes[i + 3] = UInt8(value.count >> 8)
        for j in 0..<name.count { bytes[i + 4 + j] = name[j] }
        for j in 0..<value.count { bytes[i + 4 + name.count + j] = value[j] }
    }

    // extattr_list_* returns a sequence of length-prefixed names. Like
    // extattr_get_*, a short buffer returns the prefix that actually fit.
    private func list(_ region: Range<Int>, _ namespace: UInt8, _ data: UInt64, _ count: UInt64) -> ResultCode {
        var i = region.lowerBound, size = 0
        while i < region.upperBound {
            if bytes[i] == namespace { size += 1 + Int(bytes[i + 1]) }
            i = next(i)
        }
        if data == 0 { return .value(UInt64(size)) }
        let n = min(count, UInt64(size))
        if n == 0 { return .value(0) }
        let ok = UserSpace.write(data, n) { out in
            var p = 0, j = region.lowerBound
            while j < region.upperBound && p < out.count {
                if bytes[j] == namespace {
                    let length = bytes[j + 1]
                    out[p] = length
                    p += 1
                    let copied = min(Int(length), out.count - p)
                    for k in 0..<copied { out[p + k] = bytes[j + 4 + k] }
                    p += copied
                }
                j = next(j)
            }
        }
        return ok ? .value(n) : .error(14)
    }

    mutating func apply(_ op: Operation, index: Int, namespace: UInt8, name: Span<UInt8>,
                        data: UInt64, count: UInt64) -> ResultCode {
        #if PACKAGES && XFCE
        let inode = Self.slot(index)
        var slot = Int(buffers[inode]) - 1
        if slot < 0 {
            if op == .list { return .value(0) }
            guard (1...255).contains(name.count) else { return .error(22) }
            guard op == .set else { return .error(87) }
            slot = 0
            while slot < used.count && used[slot] != 0 { slot += 1 }
            guard slot < used.count else { return .error(28) }
        }
        defer { buffers[inode] = used[slot] == 0 ? 0 : UInt8(slot + 1) }
        #else
        let slot = Self.slot(index)
        #endif
        let base = slot * Self.capacity
        let region = base..<(base + used[slot])
        if op == .list { return list(region, namespace, data, count) }
        guard (1...255).contains(name.count) else { return .error(22) }
        let old = find(region, namespace, name)
        if op == .set {
            guard count <= Int32.max else { return .error(22) }
            guard 4 + name.count + Int(count) <= Self.capacity - used[slot] + old.count else { return .error(28) }
            // Copyin must succeed before the existing record is touched.
            if count == 0 {
                replace(slot, old, namespace, name, Span())
                return .value(0)
            }
            return UserSpace.read(data, count) { value -> ResultCode in
                replace(slot, old, namespace, name, value)
                return .value(count)
            } ?? .error(14)
        }
        guard !old.isEmpty else { return .error(87) } // ENOATTR
        if op == .delete {
            resize(slot, old, to: 0)
            return .value(0)
        }
        let start = old.lowerBound + 4 + name.count
        let length = UInt64(old.upperBound - start)
        if data == 0 { return .value(length) }
        let n = min(count, length)
        if n == 0 { return .value(0) }
        let ok = UserSpace.write(data, n) { out in
            for j in 0..<out.count { out[j] = bytes[start + j] }
        }
        return ok ? .value(n) : .error(14)
    }
}
