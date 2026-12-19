// FreeBSD sys/sys/bus.h and lib/libdevinfo. Expose the drivers that
// actually attached, not everything described by firmware. The kernel
// attaches these directly at boot, without a FreeBSD newbus PCI hierarchy.
enum BusDevices {
    private enum Device: UInt8 {
        case root = 1, cpu0, cpu1, cpu2, cpu3
        case vtbd, ahci, ada, nvme, nda, vtnet, em, fb, xhci, ehci

        var bit: UInt64 { 1 << rawValue }

        var parent: Device? {
            switch self {
            case .root: nil
            case .ada: .ahci
            case .nda: .nvme
            default: .root
            }
        }

        func fields(_ emit: (String, String, String) -> Void) {
            switch self {
            case .root: emit("root0", "SwiftBSD boot devices", "root")
            case .cpu0: emit("cpu0", "Processor", "cpu")
            case .cpu1: emit("cpu1", "Processor", "cpu")
            case .cpu2: emit("cpu2", "Processor", "cpu")
            case .cpu3: emit("cpu3", "Processor", "cpu")
            case .vtbd: emit("vtbd0", "VirtIO block device", "vtbd")
            case .ahci: emit("ahci0", "AHCI controller", "ahci")
            case .ada: emit("ada0", "SATA disk", "ada")
            case .nvme: emit("nvme0", "NVMe controller", "nvme")
            case .nda: emit("nda0", "NVMe namespace", "nda")
            case .vtnet: emit("vtnet0", "VirtIO Ethernet", "vtnet")
            case .em: emit("em0", "Intel E1000 Ethernet", "em")
            case .fb: emit("fb0", "Framebuffer", "fb")
            case .xhci: emit("xhci0", "xHCI USB controller", "xhci")
            case .ehci: emit("ehci0", "EHCI USB controller", "ehci")
            }
        }

        private static func field(_ text: String, at offset: Int, in bytes: inout MutableSpan<UInt8>) -> Int {
            let source = text.utf8Span.span
            for i in 0..<source.count {
                if offset + i >= bytes.count { break }
                bytes[offset + i] = source[i]
            }
            return offset + source.count + 1
        }

        // LP64 u_device is 3,104 bytes, including trailing padding.
        // Use stable opaque IDs, never kernel pointers. All handles fit
        // in the low byte. A short sysctl read gets only the prefix.
        func encode(_ bytes: inout MutableSpan<UInt8>) {
            bytes.update(repeating: 0)
            if bytes.count > 0 { bytes[0] = rawValue }
            if bytes.count > 8 { bytes[8] = parent?.rawValue ?? 0 }
            if bytes.count > 20 { bytes[20] = 1 } // DF_ENABLED
            if bytes.count > 21 { bytes[21] = 4 } // DF_ATTACHED_ONCE
            if bytes.count > 24 { bytes[24] = 30 } // DS_ATTACHED
            fields { name, description, driver in
                let second = Self.field(name, at: 28, in: &bytes)
                let third = Self.field(description, at: second, in: &bytes)
                _ = Self.field(driver, at: third, in: &bytes)
                // No PnP string or location is available for these drivers.
            }
        }
    }

    // The attachment set is the generation cookie. A driver going
    // offline invalidates a scan without a second mutable registry.
    private static var generation: UInt64 {
        let base = Device.root.bit | Device.cpu0.bit
        #if hasFeature(Embedded)
        var bits = base
        let cpus = SMP.count
        if cpus > 1 { bits |= Device.cpu1.bit }
        if cpus > 2 { bits |= Device.cpu2.bit }
        if cpus > 3 { bits |= Device.cpu3.bit }
        #if NATIVE_DISK && !XFCE
        if VirtioBlock.rootAttached {
            switch VirtioBlock.transport {
            case .virtio: bits |= Device.vtbd.bit
            case .ahci: bits |= Device.ahci.bit | Device.ada.bit
            case .nvme: bits |= Device.nvme.bit | Device.nda.bit
            }
        }
        switch USBHost.controller {
        case .xhci: bits |= Device.xhci.bit
        case .ehci: bits |= Device.ehci.bit
        case nil: break
        }
        #endif
        #if NETWORK && VIRTIO
        if Network.interfaceRunning {
            #if arch(x86_64) && NATIVE_DISK && !XFCE
            bits |= Network.usingE1000 ? Device.em.bit : Device.vtnet.bit
            #else
            bits |= Device.vtnet.bit
            #endif
        }
        #endif
        #if GRAPHICS && FRAMEBUFFER
        if Framebuffer.available { bits |= Device.fb.bit }
        #endif
        return bits
        #else
        return base
        #endif
    }

    // u_businfo has two little-endian ints, version then generation.
    static var info: UInt64 { 2 | generation << 32 }

    static func query(_ r: UserFrame, resources: Bool,
                      reply: (UInt64, (inout MutableSpan<UInt8>) -> Void) -> ResultCode) -> ResultCode {
        let count = r.x1 & 0xffff_ffff
        guard r.x8 == 202, count == (resources ? 6 : 5) else { return .error(22) }
        guard let args = UserSpace.read(r.x0, count * 4, { $0.littleWord(at: 12) }) else { return .error(14) }
        var bits = generation
        guard args & 0xffff_ffff == bits else { return .error(22) }
        // SwiftBSD has no rman resource managers. ENOENT terminates
        // both the manager list and the device list in libdevinfo.
        guard !resources, args >> 32 < bits.nonzeroBitCount else { return .error(2) }
        for _ in 0..<(args >> 32) { bits &= bits - 1 }
        guard let device = Device(rawValue: UInt8(bits.trailingZeroBitCount)) else { return .error(2) }
        return reply(3104) { device.encode(&$0) }
    }
}
