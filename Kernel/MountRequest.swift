// FreeBSD struct iovec is two LP64 words. Only copy the options used
// here. Unknown options cannot silently weaken a requested mount policy.
struct MountRequest {
    private(set) var fdesc = false
    private(set) var readOnly = false
    private(set) var uid: UInt64?
    private(set) var gid: UInt64?
    private(set) var mode: UInt64?
    private(set) var path = InlineArray<1024, UInt8>(repeating: 0)
    private(set) var count = 0
    private var hasType = false
    private(set) var msdos = false
    private(set) var source = InlineArray<16, UInt8>(repeating: 0)
    private(set) var sourceLength = 0
    private(set) var fileMask: UInt64?
    private(set) var dirMask: UInt64?
    var typeNumber: UInt64 { msdos ? 212 : fdesc ? 89 : 135 }

    static func number(_ bytes: Span<UInt8>, base: UInt64) -> UInt64? {
        guard !bytes.isEmpty else { return nil }
        var n: UInt64 = 0
        for i in 0..<bytes.count {
            guard bytes[i] >= 48, bytes[i] - 48 < base else { return nil }
            n = n * base + UInt64(bytes[i] - 48)
            guard n < UInt32.max else { return nil }
        }
        return n
    }

    private mutating func option(_ name: Span<UInt8>, _ value: Span<UInt8>) -> UInt64? {
        if name.equals("fstype") {
            guard !hasType else { return 22 }
            if value.equals("fdescfs") { fdesc = true }
            else if value.equals("msdosfs") { msdos = true }
            else if !value.equals("tmpfs") { return 22 }
            hasType = true
        } else if name.equals("fspath") {
            guard count == 0, !value.isEmpty, value[0] == 47, value.count < path.count else { return 22 }
            count = value.count
            for i in 0..<count { path[i] = value[i] }
        } else if name.equals("from") {
            guard sourceLength == 0 else { return 22 }
            if value.count > 7, value.count < source.count, value.extracting(0..<7).equals("/dev/da") {
                sourceLength = value.count
                for i in 0..<sourceLength { source[i] = value[i] }
            } else if !value.equals("tmpfs") && !value.equals("fdescfs") { return 45 }
        } else if name.equals("mask") || name.equals("dirmask") {
            guard let n = Self.number(value, base: 10), n <= 0o777 else { return 22 }
            if name[0] == 109 { fileMask = n } else { dirMask = n }
        } else if name.equals("mode") {
            guard let n = Self.number(value, base: 8), n <= 0o1777 else { return 22 }
            mode = n
        } else if name.equals("uid") || name.equals("gid") {
            guard let n = Self.number(value, base: 10) else { return 22 }
            if name[0] == 117 { uid = n } else { gid = n }
        } else if name.equals("ro") || name.equals("rdonly") {
            readOnly = true
        } else if !name.equals("nosuid") && !name.equals("noexec") && !name.equals("rw") &&
                  !name.equals("noro") && !name.equals("noupdate") {
            return 22
        }
        return nil
    }

    private static func pointer(_ data: Span<UInt8>, _ offset: Int) -> UInt64 {
        var word: UInt64 = 0
        for i in 0..<8 { word |= UInt64(data[offset + i]) << (8 * i) }
        return word
    }

    mutating func load(_ r: UserFrame) -> UInt64? {
        let flags = r.x2 & 0xffff_ffff
        readOnly = flags & 1 != 0
        if r.x8 == 21 {
            // As in FreeBSD vfs_cmount, the old interface depends on an
            // explicit compatibility hook. tmpfs only accepts nmount.
            guard let kind = UserSpace.string(r.x0, limit: 16, tooLong: UInt64(63), {
                $0.equals("fdescfs") ? 0 : ($0.equals("tmpfs") ? 45 : 22)
            }) else { return 14 }
            if kind != 0 { return kind }
            fdesc = true
            guard let result = UserSpace.string(r.x1, limit: 1024, tooLong: UInt64(63), { name in
                option("fspath".utf8Span.span, name) ?? 0
            }) else { return 14 }
            if result != 0 { return result }
        } else {
            let n = Int(UInt32(truncatingIfNeeded: r.x1))
            guard n >= 4, n <= 1024, n % 2 == 0 else { return 22 }
            guard UserSpace.read(r.x0, UInt64(n * 16), { _ in true }) == true else { return 14 }
            for pair in 0..<(n / 2) {
                let start = r.x0 + UInt64(pair * 32)
                guard let (key, length, value, size) = UserSpace.read(start, 32, {
                    (Self.pointer($0, 0), Self.pointer($0, 8), Self.pointer($0, 16), Self.pointer($0, 24))
                }) else { return 14 }
                guard (1...1024).contains(length), size <= 65536 else { return 22 }
                guard let error = UserSpace.read(key, length, { raw -> UInt64 in
                    guard raw[raw.count - 1] == 0 else { return 22 }
                    let name = raw.extracting(0..<(raw.count - 1))
                    if name.equals("errmsg") { return 0 }
                    if size == 0 { return option(name, name.extracting(0..<0)) ?? 0 }
                    return UserSpace.read(value, size, { bytes -> UInt64 in
                        guard bytes[bytes.count - 1] == 0 else { return 22 }
                        for i in 0..<(bytes.count - 1) where bytes[i] == 0 { return 22 }
                        return option(name, bytes.extracting(0..<(bytes.count - 1))) ?? 0
                    }) ?? 14
                }) else { return 14 }
                if error != 0 { return error }
            }
            guard hasType, count > 0 else { return 22 }
        }
        guard flags & ~0xd == 0 else { return 45 }
        #if !NATIVE_DISK || XFCE || STORAGE || !hasFeature(Embedded)
        if msdos { return 45 }
        #endif
        if msdos {
            guard sourceLength > 0, mode == nil else { return 22 }
        } else if sourceLength > 0 || fileMask != nil || dirMask != nil { return 22 }
        if fdesc && (mode != nil || uid != nil || gid != nil) { return 22 }
        return nil
    }
}
