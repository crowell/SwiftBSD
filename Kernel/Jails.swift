// A flat set of addressless prisons. The scheduler serializes lookup,
// mutation and exit. A descriptor remembers the incarnation as well as
// the public jid, so recreating a jail cannot revive an old descriptor.
struct Jails {
    private struct Text {
        var bytes = InlineArray<1024, UInt8>(repeating: 0)
        var count = 0

        init() {}
        init(_ s: Span<UInt8>) {
            count = s.count
            for i in 0..<count { bytes[i] = s[i] }
        }
        init(_ number: UInt64) {
            var n = number
            repeat {
                for i in 0..<count { bytes[count - i] = bytes[count - i - 1] }
                bytes[0] = 48 + UInt8(n % 10)
                count += 1
                n /= 10
            } while n != 0
        }
        func equal(_ other: borrowing Text) -> Bool {
            guard count == other.count else { return false }
            for i in 0..<count where bytes[i] != other.bytes[i] { return false }
            return true
        }
    }

    private struct Prison {
        var jid: UInt64 = 0
        var ticket: UInt64 = 0
        var name = Text()
        var path = Text("/".utf8Span.span)
        var host = Text()
        var root = Filesystem.JailRoot()
        var members = 0
        var persistent = false
        var dying = false
    }

    private enum Key: Int {
        case jid, last, name, path, host, persist, nopersist, desc, parent, children, maximum, dying, errmsg, ipv4, ipv6
        static func parse(_ name: Span<UInt8>) -> Key? {
            if name.equals("jid") { return .jid }
            if name.equals("lastjid") { return .last }
            if name.equals("name") { return .name }
            if name.equals("path") { return .path }
            if name.equals("host.hostname") { return .host }
            if name.equals("persist") { return .persist }
            if name.equals("nopersist") { return .nopersist }
            if name.equals("desc") { return .desc }
            if name.equals("parent") { return .parent }
            if name.equals("children.cur") { return .children }
            if name.equals("children.max") { return .maximum }
            if name.equals("dying") { return .dying }
            if name.equals("errmsg") { return .errmsg }
            if name.equals("ip4.addr") { return .ipv4 }
            if name.equals("ip6.addr") { return .ipv6 }
            return nil
        }
    }

    private struct Option {
        let address, length, sizeField: UInt64

        func put(_ number: UInt64) -> Bool {
            if length == 0 { return UserSpace.write(sizeField, 8) { $0.put(0, 4) } }
            return UserSpace.write(address, 4) { $0.put(0, number, width: 4) }
        }

        func put(_ text: Text) -> Bool {
            let size = UInt64(text.count + 1)
            if length == 0 { return UserSpace.write(sizeField, 8) { $0.put(0, size) } }
            return UserSpace.write(address, size) { out in
                for i in 0..<out.count { out[i] = text.bytes[i] }
            }
        }
    }

    private struct Request {
        let flags: UInt64
        let get: Bool
        var options = InlineArray<15, Option?>(repeating: nil)
        var jid: UInt64 = 0
        var last: UInt64?
        var desc: UInt64 = 0
        var name: Text?
        var host: Text?
        var path: Text?
        var persist: Bool?

        var byDescriptor: Bool { flags & 16 != 0 }
        var wantsDescriptor: Bool { flags & 0xc0 != 0 }
        var owning: Bool { flags & 128 != 0 }
        var attach: Bool { flags & 4 != 0 }
        var create: Bool { flags & 1 != 0 }
        var update: Bool { flags & 2 != 0 }

        subscript(_ key: Key) -> Option? { options[key.rawValue] }

        mutating func legacy(_ addr: UInt64) -> UInt64? {
            guard let version = Jails.integer(addr) else { return 14 }
            guard version == 2 else { return version == 0 ? 45 : 22 }
            guard let arg = UserSpace.read(addr, 56, { bytes in
                (bytes.littleWord(at: 8), bytes.littleWord(at: 16),
                 bytes.littleWord(at: 24), bytes.littleWord(at: 32))
            }) else { return 14 }
            guard arg.3 == 0 else { return 45 }
            guard let p = UserSpace.string(arg.0, limit: 1024, { Text($0) }),
                  let h = UserSpace.string(arg.1, limit: 256, { Text($0) }) else { return 14 }
            path = p
            host = h
            if arg.2 != 0 {
                guard let n = UserSpace.string(arg.2, limit: 256, { Text($0) }) else { return 14 }
                name = n
            }
            return nil
        }

        mutating func read(_ r: UserFrame) -> UInt64? {
            let n = r.x1 & 0xffff_ffff
            guard n & 1 == 0, n <= 1024, flags & (get ? ~0xf8 : ~0xff) == 0,
                  flags & 0x30 != 0x30, get || create || update else { return 22 }
            // No nested jails or descendant searches.
            if flags & 32 != 0 { return 45 }
            if n > 64 { return 7 }
            guard n == 0 || UserSpace.accessible(r.x0, n * 16, writing: get) else { return 14 }
            for i in 0..<(n / 2) {
                let pointer = r.x0 + i * 32
                guard let data = UserSpace.read(pointer, 32, { v in
                    (v.littleWord(at: 0), v.littleWord(at: 8), v.littleWord(at: 16), v.littleWord(at: 24))
                }) else { return 14 }
                guard data.1 > 1, data.1 <= 256 else { return 22 }
                guard let result = UserSpace.read(data.0, data.1, { key -> Key? in
                    guard key[key.count - 1] == 0 else { return nil }
                    return Key.parse(key.extracting(0..<(key.count - 1)))
                }) else { return 14 }
                guard let key = result else { return 22 }
                let opt = Option(address: data.2, length: data.3, sizeField: pointer + 24)
                if opt.length > 65536 { return 22 }
                if opt.length > 0 && !UserSpace.accessible(opt.address, opt.length, writing: get || key == .desc) { return 14 }
                options[key.rawValue] = opt
            }
            guard (self[.desc] != nil) == (byDescriptor || wantsDescriptor) else {
                return self[.desc] == nil ? 2 : 22
            }
            if byDescriptor && wantsDescriptor { return 45 }
            for i in 0..<options.count {
                guard let opt = options[i], let key = Key(rawValue: i) else { continue }
                switch key {
                case .errmsg: continue
                case .ipv4, .ipv6:
                    if !get && opt.length != 0 { return 45 }
                case .name, .path, .host:
                    if get && (key != .name || byDescriptor || last != nil || jid != 0) { continue }
                    guard opt.length != 0 else { return 22 }
                    if opt.length > (key == .path ? 1024 : 256) { return 63 }
                    guard let value = UserSpace.read(opt.address, opt.length, { s -> Text? in
                        guard s[s.count - 1] == 0 else { return nil }
                        for j in 0..<(s.count - 1) where s[j] == 0 { return nil }
                        return Text(s.extracting(0..<(s.count - 1)))
                    }) else { return 14 }
                    guard let value else { return 22 }
                    if key == .name { name = value }
                    else if key == .host { host = value }
                    else { path = value }
                case .jid, .last, .desc:
                    guard opt.length == 4 else { return 22 }
                    guard let v = Jails.integer(opt.address) else { return 14 }
                    if key == .jid { jid = v }
                    if key == .desc { desc = v }
                    if key == .last { last = v }
                default:
                    if get {
                        if opt.length != 0 && opt.length != 4 { return 22 }
                    } else {
                        guard key == .persist || key == .nopersist else { return 22 }
                        guard persist == nil else { return 22 }
                        persist = key == .persist
                    }
                }
            }
            if !get && (last != nil || (path != nil && update)) { return 22 }
            if create && !attach && persist != true { return 22 }
            return nil
        }

        func output(_ p: borrowing Prison) -> UInt64? {
            // Validate all lengths before the first copyout. A zero length
            // queries the required size in the value iovec.
            for i in 0..<options.count {
                guard let o = options[i], o.length != 0, let k = Key(rawValue: i) else { continue }
                switch k {
                case .name: if o.length <= p.name.count { return 22 }
                case .host: if o.length <= p.host.count { return 22 }
                case .path: if o.length <= p.path.count { return 22 }
                default: break
                }
            }
            for i in 0..<options.count {
                guard let o = options[i], let k = Key(rawValue: i) else { continue }
                let ok: Bool
                switch k {
                case .name: ok = o.put(p.name)
                case .path: ok = o.put(p.path)
                case .host: ok = o.put(p.host)
                case .jid: ok = o.put(p.jid)
                case .persist: ok = o.put(p.persistent ? 1 : 0)
                case .nopersist: ok = o.put(p.persistent ? 0 : 1)
                case .parent, .children, .maximum: ok = o.put(0)
                case .dying: ok = o.put(p.dying ? 1 : 0)
                case .ipv4, .ipv6:
                    // Addressless jails have an empty address vector, even
                    // if libjail has reserved space for a second read.
                    ok = UserSpace.write(o.sizeField, 8) { $0.put(0, 0) }
                default: continue
                }
                if !ok { return 14 }
            }
            return nil
        }
    }

    private var prisons = InlineArray<8, Prison?>(repeating: nil)
    private var serial: UInt64 = 0
    private var lastID: UInt64 = 0
    private(set) var removing: UInt64?
    private(set) var owners: UInt64 = 0

    private static func integer(_ address: UInt64) -> UInt64? {
        UserSpace.read(address, 4) { b in
            var v: UInt64 = 0
            for i in 0..<4 { v |= UInt64(b[i]) << (i * 8) }
            return v
        }
    }

    private func find(_ id: UInt64) -> Int? {
        for i in 0..<prisons.count where prisons.span[i]?.jid == id { return i }
        return nil
    }

    private mutating func reap(_ i: Int) {
        if let p = prisons.span[i], p.members == 0 && !p.persistent {
            owners &= ~(1 << i)
            if !p.dying { Filesystem.retireJail(p.ticket) }
            p.root.pin(-1)
            prisons[i] = nil
        }
    }

    private mutating func remove(_ i: Int) -> UInt64? {
        guard let p = prisons.span[i], !p.dying else { return nil }
        prisons[i]?.persistent = false
        prisons[i]?.dying = true
        owners &= ~(1 << i)
        Filesystem.retireJail(p.ticket)
        reap(i)
        return p.jid
    }

    mutating func ownerExit() -> UInt64? {
        guard let i = Filesystem.takeJailClose() else { return nil }
        return remove(i)
    }

    mutating func inherit(_ jid: UInt64) {
        if let i = find(jid) { prisons[i]?.members += 1 }
    }

    mutating func leave(_ jid: UInt64) {
        if let i = find(jid) {
            prisons[i]?.members -= 1
            reap(i)
        }
    }

    func shutdown() {
        for i in 0..<prisons.count { prisons.span[i]?.root.pin(-1) }
    }

    func sysctl(_ r: UserFrame, jid: UInt64) -> ResultCode {
        guard let i = find(jid), let p = prisons.span[i] else { return .error(3) }
        return SystemInfo.sysctl(r, uid: 65534, jailHost: p.host.bytes.span.extracting(0...p.host.count))
    }

    // Deliberately narrow initial profile. Deny admin, unscoped IPC,
    // network, device control and cross-process calls until namespaced.
    static func permits(_ r: UserFrame) -> Bool {
        switch r.x8 {
        case 1...4, 6, 7, 12, 17, 20, 24, 25, 33, 37, 39, 43, 47, 53, 58, 59,
             65, 73...75, 78, 81, 89, 116, 117, 120, 121, 165, 194, 202, 232, 234,
             240, 244, 253, 289, 326, 331, 340, 341, 343, 345, 346, 360, 361, 376,
             416, 417, 421...423, 429, 431, 432, 456, 475, 477, 478, 489, 500,
             532, 551, 552, 554, 563, 570, 573, 592: return true
        #if FFCLOCK
        case 241, 243: return true // unprivileged reads, never setestimate
        #endif
        case 487, 561: return r.x2 == .max // only the calling task
        case 5, 499:
            // Read-only opens. No creation or truncation.
            let flags = r.x8 == 5 ? r.x1 : r.x2
            return flags & 0x603 == 0
        default: return false
        }
    }

    mutating func call(_ r: UserFrame, process: inout Process, attachable: Bool) -> ResultCode {
        removing = nil
        let direct = r.x8 == 436 || r.x8 == 508 || r.x8 == 597 || r.x8 == 598
        let flags = r.x8 == 338 ? 5 : direct ? (r.x8 == 436 || r.x8 == 597 ? 4 : 0) : r.x2 & 0xffff_ffff
        var req = Request(flags: flags, get: r.x8 == 506)
        if r.x8 == 338 {
            if let e = req.legacy(r.x0) { return .error(e) }
        } else if direct {
            req.jid = r.x0 & 0xffff_ffff
        } else if let e = req.read(r) { return .error(e) }

        var found: Int?
        if req.byDescriptor || r.x8 == 597 || r.x8 == 598 {
            let result = process.fs.jailTicket(direct ? r.x0 : req.desc, privileged: !req.get)
            guard case .value(let ticket) = result else { return result }
            guard let i = find(ticket & 0xfffff), prisons.span[i]?.ticket == ticket else { return .error(2) }
            if !direct && !req.get && req.jid != 0 && req.jid != ticket & 0xfffff { return .error(22) }
            found = i
        } else {
            if !req.get && process.uid != 0 { return .error(1) }
            if let last = req.last {
                var best = UInt64.max
                for i in 0..<prisons.count {
                    if let p = prisons.span[i], !p.dying, p.jid > last && p.jid < best {
                        found = i
                        best = p.jid
                    }
                }
            } else if req.jid != 0 {
                found = find(req.jid)
            } else if let name = req.name {
                for i in 0..<prisons.count where prisons.span[i]?.name.equal(name) == true {
                    found = i
                }
            }
        }
        if req.owning && process.uid != 0 { return .error(1) }
        if let i = found, prisons.span[i]?.dying == true && !(req.get && req.flags & 8 != 0) {
            return .error(direct ? 22 : 2)
        }
        if !req.get && !direct && req.jid > 999999 { return .error(22) }
        if found == nil && !req.create { return .error(direct ? 22 : 2) }
        if found != nil && req.create && !req.update { return .error(17) }
        if req.attach && (!attachable || !process.fs.canJoinJail) { return .error(45) }

        var position = found
        if position == nil {
            for i in 0..<prisons.count where prisons.span[i] == nil {
                position = i
                break
            }
        }
        guard let i = position else { return .error(35) }
        var p = prisons.span[i] ?? Prison()
        if direct && !req.attach {
            removing = remove(i)
            return .value(0)
        } else if req.get {
            if let e = req.output(p) { return .error(e) }
        } else {
            if found == nil {
                p.jid = req.jid
                if p.jid == 0 {
                    repeat { lastID = lastID % 999999 + 1 } while find(lastID) != nil
                    p.jid = lastID
                }
                guard serial < (UInt64.max >> 23) else { return .error(35) }
                serial += 1
                p.ticket = serial << 23 | UInt64(i) << 20 | p.jid
                p.name = Text(p.jid)
                if let path = req.path { p.path = path }
                if let e = p.root.resolve(p.path.bytes.span.extracting(0..<p.path.count), fs: process.fs) { return .error(e) }
            }
            if let name = req.name {
                var numeric = true
                for j in 0..<name.count {
                    if name.bytes[j] == 46 { return .error(45) }
                    if !(48...57).contains(name.bytes[j]) { numeric = false }
                }
                let number = Text(p.jid)
                if name.count != 0 && numeric && !name.equal(number) { return .error(22) }
                p.name = name.count == 0 ? number : name
            }
            for j in 0..<prisons.count where i != j && prisons.span[j]?.name.equal(p.name) == true {
                return .error(17)
            }
            if let h = req.host { p.host = h }
            if let keep = req.persist { p.persistent = keep }
        }
        if req.wantsDescriptor, let output = req[.desc] {
            let result = process.fs.installJail(p.ticket, privileged: process.uid == 0,
                                                owning: req.owning, address: output.address)
            if case .error = result { return result }
            if req.owning { owners |= 1 << i }
        }
        if req.attach {
            p.root.attach(&process.fs)
            process.jid = p.jid
            p.members += 1
        }
        if found == nil { p.root.pin(1) }
        prisons[i] = p
        reap(i)
        return .value(direct ? 0 : p.jid)
    }
}
