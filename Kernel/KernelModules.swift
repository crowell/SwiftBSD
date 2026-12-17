// A single statically linked kernel. Each component has one permanent
// reference from the kernel, independent of whether a device is attached.
// Use a SwiftBSD namespace so these IDs cannot imply FreeBSD .ko support.
enum KernelModules {
    private static let last = 10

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
        case 8: body("swiftbsd/ramfb")
        #if arch(arm64)
        case 9: body("swiftbsd/virtio_input")
        #else
        case 9: body("swiftbsd/atkbd")
        #endif
        #if FRAMEBUFFER
        case 10: body("swiftbsd/framebuffer")
        #endif
        #endif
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
                if bytes.extracting(start..<bytes.count).equals("kernel") { return .value(1) }
            } else {
                for i in 1...last {
                    if withModule(i, { bytes.equals($0) }) == true { return .value(UInt64(i)) }
                }
            }
            return .error(2)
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
            guard id == 1 else { return .error(2) }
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
                // Report the actual linked span including BSS and boot stack,
                // while keeping the load address at 1040 private for everyone.
                out.put(1048, kernel_image_size())
                if version == 2080 {
                    for i in 0..<text.count { out[1056 + i] = text[i] }
                }
            } else {
                out.put(0, version, width: 4)
            }
        }
        return ok ? .value(0) : .error(14)
    }

    static func call(_ r: UserFrame) -> ResultCode {
        let id = Int(Int32(truncatingIfNeeded: r.x0))
        switch r.x8 {
        case 300, 302: // modnext and modfnext traverse the same built-ins
            if r.x8 == 300 && id == 0 { return .value(1) }
            guard withModule(id, { _ in true }) == true else { return .error(2) }
            for i in (id + 1)..<(last + 1) {
                if withModule(i, { _ in true }) == true { return .value(UInt64(i)) }
            }
            return .value(0)
        case 301: return withModule(id) { stat(r.x1, id: id, file: false, name: $0) } ?? .error(2)
        case 308: return stat(r.x1, id: id, file: true, name: "kernel")
        case 303, 306: return find(r.x0, file: r.x8 == 306)
        case 307: // kldnext
            if id == 0 { return .value(1) }
            return id == 1 ? .value(0) : .error(2)
        case 309: return id == 1 ? .value(1) : .error(2) // kldfirstmod
        default: return .error(78)
        }
    }
}
