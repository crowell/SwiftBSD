// The statically linked components have permanent references. The optional
// mac_ifoff policy can be activated separately by name. Its code is built
// into the Swift kernel. External object files are never linked or run.
enum KernelModules {
    private static let last = 12

    private static func withModule<T>(_ id: Int, _ body: (String) -> T) -> T? {
        switch id {
        case 1: body("swiftbsd/pty")
        #if arch(arm64)
        case 2: body("swiftbsd/pl011")
        #else
        case 2: body("swiftbsd/com1")
        #endif
        case 3: body("swiftbsd/tmpfs")
        #if FULL_BASE
        case 4: body("swiftbsd/base")
        #else
        case 4: body("swiftbsd/world")
        #endif
        #if VIRTIO
        #if arch(arm64)
        case 5: body("swiftbsd/virtio_mmio")
        #else
        case 5: body("swiftbsd/virtio_pci")
        #endif
        #if STORAGE
        case 6: body("swiftbsd/virtio_blk")
        #endif
        #if NETWORK
        case 7: body("swiftbsd/virtio_net")
        #endif
        #endif
        #if GRAPHICS
        #if GOP
        case 8: body("swiftbsd/gop")
        #else
        case 8: body("swiftbsd/ramfb")
        #endif
        #if arch(arm64)
        case 9: body("swiftbsd/virtio_input")
        #else
        case 9: body("swiftbsd/atkbd")
        #endif
        #if FRAMEBUFFER
        case 10: body("swiftbsd/framebuffer")
        #endif
        #endif
        case 11: body("nfssvc")
        case 12: body("nfscommon")
        case last + 1 where MACInterface.active != nil: body("mac_ifoff")
        default: nil
        }
    }

    private static func find(_ address: UInt64, file: Bool) -> ResultCode {
        UserSpace.string(address, limit: 1024, tooLong: ResultCode.error(63)) { bytes in
            if file {
                // kldfind compares basenames. No disk path is known for
                // the boot image, so use the logical kernel filename.
                var start = 0
                for i in 0..<bytes.count where bytes[i] == 47 { start = i + 1 }
                let name = bytes.extracting(start..<bytes.count)
                if name.equals("kernel") { return .value(1) }
                if MACInterface.active != nil && policyName(name) { return .value(2) }
            } else {
                for i in 1...(last + 1) {
                    if withModule(i, { bytes.equals($0) }) == true { return .value(UInt64(i)) }
                }
            }
            return .error(2)
        } ?? .error(14)
    }

    private static func policyName(_ name: Span<UInt8>) -> Bool {
        name.equals("mac_ifoff") || name.equals("mac_ifoff.ko")
    }

    private static func load(_ address: UInt64, uid: UInt64) -> ResultCode {
        UserSpace.string(address, limit: 1024, tooLong: ResultCode.error(63)) { name in
            guard uid == 0 else { return .error(1) }
            guard policyName(name) else { return .error(2) }
            guard MACInterface.active == nil else { return .error(17) }
            MACInterface.active = MACInterface()
            return .value(2)
        } ?? .error(14)
    }

    // FreeBSD 15.2 sys/linker.h and sys/module.h, LP64. As in kern_module.c,
    // lookup precedes copyin for modstat. kldstat checks the version first.
    private static func stat(_ address: UInt64, id: Int, file: Bool, name: String) -> ResultCode {
        guard let version = UserSpace.read(address, 4, { bytes in
            var v: UInt64 = 0
            for i in 0..<4 { v |= UInt64(bytes[i]) << (8 * i) }
            return v
        }) else { return .error(14) }
        if file {
            guard version == 2080 || version == 1056 else { return .error(22) }
            guard id == 1 || (id == 2 && MACInterface.active != nil) else { return .error(2) }
        } else {
            guard version == 1048 || version == 56 else { return .error(22) }
        }
        let ok = UserSpace.write(address, version) { out in
            out.update(repeating: 0)
            let text = name.utf8Span.span
            for i in 0..<text.count { out[4 + i] = text[i] }
            let refs = version == 56 ? 36 : 1028
            out.put(refs, 1, width: 4)
            out.put(refs + 4, UInt64(id), width: 4)
            if file {
                // Only the policy state is separate. Its code is already
                // counted in the kernel. Keep both load addresses private.
                out.put(1048, id == 1 ? kernel_image_size() : UInt64(MemoryLayout<MACInterface>.size))
                if version == 2080 {
                    for i in 0..<text.count { out[1056 + i] = text[i] }
                }
            } else {
                out.put(0, version, width: 4)
            }
        }
        return ok ? .value(0) : .error(14)
    }

    // Only identity data from Arch/identity.inc are exported. Never expose
    // code, writable kernel memory, or symbols to an unprivileged caller.
    private static func symbol(_ address: UInt64, file: Int, cmd: UInt64, uid: UInt64) -> ResultCode {
        guard let input = UserSpace.read(address, 32, { data in
            (data.littleWord(at: 0) & 0xffff_ffff, data.littleWord(at: 8))
        }) else { return .error(14) }
        guard input.0 == 32, cmd & 0xffff_ffff == 1 else { return .error(22) }
        guard uid == 0 else { return .error(1) }
        return UserSpace.string(input.1, limit: 1024, tooLong: ResultCode.error(63)) { name in
            guard file == 0 || file == 1 else { return .error(2) }
            let offset: UInt64
            let size: UInt64
            if name.equals("osreldate") { offset = 0; size = 4 }
            else if name.equals("ostype") { offset = 4; size = 8 }
            else if name.equals("osrelease") { offset = 12; size = 32 }
            else if name.equals("version") { offset = 44; size = 256 }
            else { return .error(2) }
            // Leave version, padding and the caller's name pointer alone.
            return UserSpace.write(address + 16, 16) { out in
                out.put(0, kernel_identity() + offset)
                out.put(8, size)
            } ? .value(0) : .error(14)
        } ?? .error(14)
    }

    static func call(_ r: UserFrame, uid: UInt64 = .max) -> ResultCode {
        let id = Int(Int32(truncatingIfNeeded: r.x0))
        switch r.x8 {
        case 337: return symbol(r.x2, file: id, cmd: r.x1, uid: uid)
        case 304: return load(r.x0, uid: uid)
        case 305, 444:
            if r.x8 == 444 && r.x1 & 0xffff_ffff > 1 { return .error(22) }
            guard uid == 0 else { return .error(1) }
            if id == 1 { return .error(16) }
            guard id == 2, MACInterface.active != nil else { return .error(2) }
            MACInterface.active = nil
            return .value(0)
        case 300, 302: // modnext includes active policies, modfnext stays in the file
            if r.x8 == 300 && id == 0 { return .value(1) }
            guard withModule(id, { _ in true }) == true else { return .error(2) }
            if id == last + 1 { return .value(0) }
            let limit = r.x8 == 300 ? last + 1 : last
            for i in (id + 1)..<(limit + 1) {
                if withModule(i, { _ in true }) == true { return .value(UInt64(i)) }
            }
            return .value(0)
        case 301: return withModule(id) { stat(r.x1, id: id, file: false, name: $0) } ?? .error(2)
        case 308:
            if id == 2 { return stat(r.x1, id: id, file: true, name: "mac_ifoff.ko") }
            return stat(r.x1, id: id, file: true, name: "kernel")
        case 303, 306: return find(r.x0, file: r.x8 == 306)
        case 307: // kldnext
            if id == 0 { return .value(1) }
            if id == 1 { return .value(MACInterface.active == nil ? 0 : 2) }
            return id == 2 && MACInterface.active != nil ? .value(0) : .error(2)
        case 309: // kldfirstmod
            if id == 1 { return .value(1) }
            return id == 2 && MACInterface.active != nil ? .value(UInt64(last + 1)) : .error(2)
        default: return .error(78)
        }
    }
}
