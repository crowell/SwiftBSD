// FreeBSD 15.2 sys/sys/acl.h and sys/kern/subr_acl_posix1e.c.
// POSIX.1e lists retain entry order. The mode remains authoritative for
// USER_OBJ, OTHER, and MASK (or GROUP_OBJ without a mask), as on UFS.
struct FileACL {
    private enum Tag: UInt32 {
        case owner = 1, user = 2, owningGroup = 4, group = 8, mask = 16, other = 32
    }
    private struct Entry {
        var tag: Tag
        var id: UInt32 = .max
        var bits: UInt8 = 0
    }

    // FreeBSD's current ABI reserves 254 entries, but UFS POSIX.1e ACLs
    // must also fit struct oldacl, which permits only 32.
    static let maximum: UInt64 = 254
    private var entries = InlineArray<32, Entry>(repeating: Entry(tag: .owner))
    private var count = 0
    private var masked = false
    private(set) var mode: UInt64 = 0
    var empty: Bool { count == 0 }

    private static func word(_ data: Span<UInt8>, _ offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for j in 0..<4 { value |= UInt32(data[offset + j]) << (8 * j) }
        return value
    }

    // Types 0/1 retain the pre-FreeBSD 8 ABI, with mode_t permissions
    // and two bytes of padding per entry. Types 2/3 use struct acl.
    private init?(_ data: Span<UInt8>, old: Bool) {
        if !old && Self.word(data, 0) != Self.maximum { return nil }
        count = Int(Self.word(data, old ? 0 : 4))
        guard (3...entries.count).contains(count) else { return nil }
        var seen: UInt32 = 0
        var groupBits: UInt64 = 0
        for i in 0..<count {
            let offset = old ? 4 + i * 12 : 24 + i * 16
            guard let tag = Tag(rawValue: Self.word(data, offset)) else { return nil }
            let id = Self.word(data, offset + 4)
            let bits = Self.word(data, offset + 8) & (old ? 0xffff : .max)
            // acl_posix1e_check checks tags, qualifiers and rwx bits.
            // UFS stores struct oldacl, discarding ae_entry_type and
            // ae_flags even when a caller supplies the modern layout.
            guard bits <= 7 else { return nil }
            let named = tag == .user || tag == .group
            if named {
                guard id != .max else { return nil }
            } else if seen & tag.rawValue != 0 { return nil }
            seen |= tag.rawValue
            entries[i] = Entry(tag: tag, id: named ? id : .max, bits: UInt8(bits))
            switch tag {
            case .owner: mode |= UInt64(bits) << 6
            case .owningGroup: groupBits = UInt64(bits) << 3
            case .mask:
                mode |= UInt64(bits) << 3
                masked = true
            case .other: mode |= UInt64(bits)
            case .user, .group: break
            }
        }
        let required = Tag.owner.rawValue | Tag.owningGroup.rawValue | Tag.other.rawValue
        guard seen & required == required else { return nil }
        if !masked {
            guard seen & (Tag.user.rawValue | Tag.group.rawValue) == 0 else { return nil } // named entries require a mask
            mode |= groupBits
        }
    }

    init() {}

    static func read(_ address: UInt64, old: Bool, into result: inout FileACL) -> UInt64? {
        guard let valid = UserSpace.read(address, old ? 388 : 4088, { bytes in
            guard let list = FileACL(bytes, old: old) else { return false }
            result = list
            return true
        }) else { return 14 }
        return valid ? nil : 22
    }

    // A nil mode denotes a directory's default list. A missing default
    // is empty, whereas a missing access list expands to the mode's triad.
    func write(_ address: UInt64, old: Bool, mode: UInt64?) -> ResultCode {
        if !old {
            guard let maximum = UserSpace.read(address, 4, { Self.word($0, 0) }) else { return .error(14) }
            guard maximum == Self.maximum else { return .error(22) }
        }
        let ok = UserSpace.write(address, old ? 388 : 4088) { data in
            data.update(repeating: 0)
            let total = empty && mode != nil ? 3 : count
            if !old { data.put(0, Self.maximum, width: 4) }
            data.put(old ? 0 : 4, UInt64(total), width: 4)
            for i in 0..<total {
                let offset = old ? 4 + i * 12 : 24 + i * 16
                let entry = empty ? Entry(tag: i == 0 ? .owner : i == 1 ? .owningGroup : .other) : entries[i]
                var bits = UInt64(entry.bits)
                if let mode {
                    switch entry.tag {
                    case .owner: bits = mode >> 6 & 7
                    case .mask: bits = mode >> 3 & 7
                    case .owningGroup where !masked: bits = mode >> 3 & 7
                    case .other: bits = mode & 7
                    default: break
                    }
                }
                data.put(offset, UInt64(entry.tag.rawValue), width: 4)
                data.put(offset + 4, UInt64(entry.id), width: 4)
                data.put(offset + 8, bits, width: old ? 2 : 4)
            }
        }
        return ok ? .value(0) : .error(14)
    }

    // Owner and privileged checks are shared with mode-only files.
    // Named users outrank every group. One matching group must grant
    // the entire request. A group match excludes the OTHER fallback.
    func access(_ request: UInt64, file: FilePermissions, uid: UInt64,
                groups: borrowing GroupSet, directory: Bool) -> UInt64? {
        if !masked || uid == 0 || uid == file.uid {
            return file.access(request, user: uid, groups: groups, directory: directory)
        }
        let mask = file.mode >> 3 & 7
        var matched = false
        var granted = false
        for i in 0..<count {
            let entry = entries[i]
            let accepts = request & ~(UInt64(entry.bits) & mask) == 0
            switch entry.tag {
            case .user where entry.id == uid: return accepts ? nil : 13
            case .owningGroup where groups.contains(file.gid), .group where groups.contains(UInt64(entry.id)):
                matched = true
                granted = granted || accepts
            default: break
            }
        }
        if matched { return granted ? nil : 13 }
        return request & ~(file.mode & 7) == 0 ? nil : 13
    }
}
