#if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
// VirtIO 1.2 section 5.7. One 2D scanout, one outstanding fenced command.
// Only the boot CPU and serialized display operations own the control queue.
// Never recycle a descriptor after a timeout or malformed used entry.
enum VirtioGPU {
    struct Mode: Equatable {
        var width, height: UInt64
        var size: UInt64 { width * height * 4 }
        static let initial = Mode(width: 1024, height: 768)
    }

    private struct Queue {
        var regs: UInt32 = 0
        var index: UInt16 = 0
        var fence: UInt64 = 0
        var scanout: UInt64 = 0
        var active = Mode.initial
        var preferred = Mode.initial
        var base: UInt32 { UInt32(display_dma()) + 5 * 4096 }

        mutating func start(_ device: UInt32) -> Bool {
            let version = virtio_read32(device + 4)
            guard version == 1 || version == 2 else { return false }
            regs = device
            virtio_write32(regs + 0x70, 0)
            guard virtio_read32(regs + 0x70) == 0 else { return false }
            virtio_write32(regs + 0x70, 1)
            virtio_write32(regs + 0x70, 3)
            virtio_write32(regs + 0x24, 0)
            virtio_write32(regs + 0x20, 0)
            if version == 2 {
                virtio_write32(regs + 0x14, 1)
                guard virtio_read32(regs + 0x10) & 1 != 0 else { return false }
                virtio_write32(regs + 0x24, 1)
                virtio_write32(regs + 0x20, 1)
                virtio_write32(regs + 0x70, 11)
                guard virtio_read32(regs + 0x70) & 8 != 0 else { return false }
            } else { virtio_write32(regs + 0x28, 4096) }
            virtio_write32(regs + 0x30, 0)
            guard virtio_read32(regs + 0x34) >= 64 else { return false }
            virtio_write32(regs + 0x38, 64)
            let address = UInt64(base)
            DisplayHardware.prepare(5) { page in
                page.put(0, address + 1280)
                page.put(12, 1, width: 2) // NEXT
                page.put(14, 1, width: 2)
                page.put(16, address + 2048)
                page.put(24, 408, width: 4)
                page.put(28, 2, width: 2) // WRITE
                page.put(1024, 1, width: 2) // NO_INTERRUPT
            }
            virtio_fence()
            if version == 2 {
                virtio_write32(regs + 0x80, base)
                virtio_write32(regs + 0x84, 0)
                virtio_write32(regs + 0x90, base + 1024)
                virtio_write32(regs + 0x94, 0)
                virtio_write32(regs + 0xa0, base + 4096)
                virtio_write32(regs + 0xa4, 0)
                virtio_write32(regs + 0x44, 1)
            } else {
                virtio_write32(regs + 0x3c, 4096)
                virtio_write32(regs + 0x40, base >> 12)
            }
            virtio_write32(regs + 0x70, version == 2 ? 15 : 7)
            return refresh() && create(1, .initial, display_frame()) && select(1, .initial)
        }

        // The longest request is 56 bytes. The ring and response occupy
        // disjoint portions of a DMA page which is never mapped by Xorg.
        @inline(never)
        mutating func submit(_ op: UInt64, _ length: UInt64, _ a: UInt64 = 0,
                             _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) -> Bool {
            guard regs != 0 else { return false }
            fence &+= 1
            let token = fence
            DisplayHardware.prepare(5) { page in
                page.put(8, length, width: 4)
                page.put(1280, op | 1 << 32)
                page.put(1288, token)
                page.put(1296, 0)
                page.put(1304, a)
                page.put(1312, b)
                page.put(1320, c)
                page.put(1328, d)
                page.put(2048, 0)
            }
            let record = base + 4100 + UInt32(index & 63) * 8
            // All available entries point at the same head, descriptor 0.
            index &+= 1
            virtio_release(UInt64(base + 1026), index)
            virtio_fence()
            virtio_write32(regs + 0x50, 0)
            let start = clock_ticks()
            while virtio_acquire(UInt64(base + 4098)) != index {
                if clock_ticks() &- start > SystemInfo.frequency / 4 {
                    regs = 0
                    Console.write("VirtIO GPU control timeout\n")
                    return false
                }
            }
            let length = virtio_read32(record + 4)
            guard virtio_read32(record) == 0, length >= 24, length <= 408,
                  virtio_read32(base + 2052) & 1 != 0,
                  virtio_read32(base + 2056) == UInt32(truncatingIfNeeded: token),
                  virtio_read32(base + 2060) == UInt32(token >> 32) else {
                regs = 0
                return false
            }
            let response = virtio_read32(base + 2048)
            return op == 0x100 ? response == 0x1101 && length == 408 : response == 0x1100
        }

        mutating func refresh() -> Bool {
            guard regs != 0 else { return false }
            // Clear before querying so a simultaneous second resize survives.
            virtio_write32(regs + 0x104, 1)
            let irq = virtio_read32(regs + 0x60)
            if irq != 0 { virtio_write32(regs + 0x64, irq) }
            guard submit(0x100, 24) else { return false }
            let w = UInt64(virtio_read32(base + 2080))
            let h = UInt64(virtio_read32(base + 2084))
            if virtio_read32(base + 2088) != 0 && w != 0 && h != 0 {
                preferred = Mode(width: min(3840, max(640, w)), height: min(2160, max(480, h)))
            }
            return true
        }

        mutating func create(_ id: UInt64, _ mode: Mode, _ address: UInt64) -> Bool {
            guard submit(0x101, 40, id | 2 << 32, mode.width | mode.height << 32) else { return false }
            if submit(0x106, 48, id | 1 << 32, address, mode.size) { return true }
            _ = submit(0x102, 32, id)
            return false
        }

        mutating func select(_ id: UInt64, _ mode: Mode) -> Bool {
            let rect = mode.width | mode.height << 32
            guard submit(0x105, 56, 0, rect, 0, id),
                  submit(0x103, 48, 0, rect, id << 32) else { return false }
            scanout = id
            active = mode
            return submit(0x104, 48, 0, rect, id)
        }

        mutating func damage(_ x: UInt64, _ y: UInt64, _ w: UInt64, _ h: UInt64) -> Bool {
            guard x < active.width, y < active.height, w > 0, h > 0,
                  w <= active.width - x, h <= active.height - y else { return false }
            let pos = x | y << 32, size = w | h << 32
            let offset = (active.width * y + x) * 4
            return submit(0x105, 56, pos, size, offset, scanout)
                && submit(0x104, 48, pos, size, scanout)
        }
    }

    private nonisolated(unsafe) static var queue = Queue()
    static var available: Bool { unsafe queue.regs != 0 }
    static var active: Mode { unsafe queue.active }
    static var preferred: Mode {
        if available && virtio_read32(unsafe queue.regs + 0x100) & 1 != 0 { _ = unsafe queue.refresh() }
        return unsafe queue.preferred
    }
    static func attach() -> Bool {
        for i in 0..<32 {
            let device = 0x0a00_0000 + UInt32(i * 0x200)
            guard virtio_read32(device) == 0x74726976, virtio_read32(device + 8) == 16 else { continue }
            if unsafe queue.start(device) {
                Console.write("VirtIO GPU 2D scanout online\n")
                return true
            }
            unsafe queue.regs = 0
            Console.write("VirtIO GPU initialization failed\n")
            break
        }
        return false
    }
    static func create(_ id: UInt64, _ mode: Mode, _ address: UInt64) -> Bool {
        unsafe queue.create(id, mode, address)
    }
    static func select(_ id: UInt64, _ mode: Mode) -> Bool { unsafe queue.select(id, mode) }
    static func destroy(_ id: UInt64) -> Bool {
        guard id > 1, unsafe queue.scanout != id else { return false }
        return unsafe queue.submit(0x102, 32, id)
    }
    static func damage(_ x: UInt64, _ y: UInt64, _ w: UInt64, _ h: UInt64) -> Bool {
        unsafe queue.damage(x, y, w, h)
    }
}
#endif
