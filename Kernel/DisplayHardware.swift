#if GRAPHICS && !GOP
// QEMU ramfb (fw_cfg file "etc/ramfb"). The firmware interface is big
// endian even on little-endian guests. Only the video driver can form
// these two spans over linker-reserved, identity-mapped supervisor memory.
enum DisplayHardware {
    static let width = 1024, height = 768

    enum Surface: Int { case front, work, wallpaper }

    static func pixels(_ surface: Surface, _ paint: (inout MutableSpan<UInt32>) -> Void) {
        precondition(display_dma() - display_frame() == UInt64(3 * width * height * 4))
        let address = unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(display_frame()) + UInt(surface.rawValue * width * height * 4))!
        let buffer = unsafe UnsafeMutableBufferPointer(start: address, count: width * height)
        var span = unsafe buffer.mutableSpan
        paint(&span)
    }

    // Caller owns a whole DMA page while constructing a request, before
    // publishing it to fw_cfg or enabling the corresponding input queue.
    static func prepare(_ page: Int, _ body: (inout MutableSpan<UInt8>) -> Void) {
        precondition(page >= 0 && page < 7)
        let base = display_dma() + UInt64(page * 4096)
        let address = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(base))!
        let buffer = unsafe UnsafeMutableBufferPointer(start: address, count: 4096)
        var span = unsafe buffer.mutableSpan
        body(&span)
    }

    private static func number(_ bytes: Int) -> UInt32 {
        var n: UInt32 = 0
        for _ in 0..<bytes { n = n << 8 | UInt32(display_next()) }
        return n
    }

    static func attach() -> Bool {
        #if arch(arm64) && XFCE && FRAMEBUFFER
        if VirtioGPU.attach() { return true }
        #endif
        display_select(0)
        guard number(4) == 0x51454d55 else { return false } // QEMU
        display_select(1)
        guard display_next() & 2 != 0 else { return false } // DMA supported
        display_select(0x19)
        let count = number(4)
        guard count <= 4096 else { return false }
        for _ in 0..<count {
            let size = number(4)
            let selector = number(2)
            _ = number(2)
            let literal = "etc/ramfb"
            let name = literal.utf8Span.span
            var match = true
            for i in 0..<56 {
                let byte = display_next()
                if i <= name.count && byte != (i < name.count ? name[i] : 0) { match = false }
            }
            if !match { continue }
            guard size == 28 else { return false }
            prepare(0) { page in
                page.put(0, UInt64((selector << 16 | 0x18).bigEndian), 4) // SELECT | WRITE
                page.put(4, UInt64(UInt32(28).bigEndian), 4)
                page.put(8, (display_dma() + 16).bigEndian, 8)
                page.put(16, display_frame().bigEndian, 8)
                page.put(24, UInt64(UInt32(0x34325258).bigEndian), 4) // DRM_FORMAT_XRGB8888
                page.put(28, 0, 4)
                page.put(32, UInt64(UInt32(width).bigEndian), 4)
                page.put(36, UInt64(UInt32(height).bigEndian), 4)
                page.put(40, UInt64(UInt32(width * 4).bigEndian), 4)
            }
            display_submit()
            for _ in 0..<4096 {
                let status = display_status()
                if status == 0 { return true }
                if status & 0x0100_0000 != 0 { return false }
            }
            return false
        }
        return false
    }
}

private extension MutableSpan where Element == UInt8 {
    mutating func put(_ offset: Int, _ number: UInt64, _ count: Int) {
        for i in 0..<count { self[offset + i] = UInt8(truncatingIfNeeded: number >> (i * 8)) }
    }
}

#if arch(arm64)
// Polled virtio-input event queue. All descriptor addresses come from our
// fixed 8 KiB allocation. Never follow a device-provided pointer or length.
private struct DisplayInputQueue {
    var regs: UInt32 = 0
    var base: UInt32 = 0
    var consumed: UInt16 = 0
    var available: UInt16 = 64

    mutating func attach(_ mmio: UInt32, page: Int) -> Bool {
        let modern = virtio_read32(mmio + 4) == 2
        guard modern || virtio_read32(mmio + 4) == 1 else { return false }
        regs = mmio
        base = UInt32(display_dma()) + UInt32(page * 4096)
        virtio_write32(regs + 0x70, 0)
        guard virtio_read32(regs + 0x70) == 0 else { return false }
        virtio_write32(regs + 0x70, 1)
        virtio_write32(regs + 0x70, 3)
        virtio_write32(regs + 0x24, 0)
        virtio_write32(regs + 0x20, 0)
        if modern {
            virtio_write32(regs + 0x14, 1)
            guard virtio_read32(regs + 0x10) & 1 != 0 else { return false }
            virtio_write32(regs + 0x24, 1)
            virtio_write32(regs + 0x20, 1) // VERSION_1
            virtio_write32(regs + 0x70, 11)
            guard virtio_read32(regs + 0x70) & 8 != 0 else { return false }
        } else {
            virtio_write32(regs + 0x28, 4096)
        }
        virtio_write32(regs + 0x30, 0)
        guard virtio_read32(regs + 0x34) >= 64 else { return false }
        virtio_write32(regs + 0x38, 64)
        DisplayHardware.prepare(page) { data in
            for i in 0..<64 {
                data.put(16 * i, UInt64(base) + 2048 + UInt64(i * 8), 8)
                data.put(16 * i + 8, 8, 4)
                data.put(16 * i + 12, 2, 2) // device writable
                data.put(1028 + 2 * i, UInt64(i), 2)
            }
            data.put(1024, 1, 2) // poll, no interrupt
            data.put(1026, 64, 2)
        }
        virtio_fence()
        if modern {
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
        virtio_write32(regs + 0x70, modern ? 15 : 7)
        virtio_write32(regs + 0x50, 0)
        return true
    }

    mutating func drain(_ px: inout Int, _ py: inout Int, _ down: inout Bool,
                        _ key: (Int, Bool) -> Void, _ pointer: (Int, Int, Bool) -> Void) {
        func consume(_ event: UInt32, _ value: UInt32) {
            let code = Int(event >> 16)
            switch event & 0xffff {
            case 0: if code == 0 { pointer(px, py, down) } // SYN_REPORT
            case 1:
                if code == 272 { down = value != 0 }
                else { key(code, value != 0) }
            case 3:
                let position = min(Int(value), 32767)
                #if XFCE && FRAMEBUFFER
                let width = Int(VirtioGPU.active.width), height = Int(VirtioGPU.active.height)
                #else
                let width = 1024, height = 768
                #endif
                if code == 0 { px = position * width / 32768 }
                if code == 1 { py = position * height / 32768 }
            default: break
            }
        }

        if regs == 0 { return }
        let n = virtio_acquire(UInt64(base + 4098)) &- consumed
        if n == 0 { return }
        if n > 64 { regs = 0; return }
        for _ in 0..<n {
            let record = base + 4100 + UInt32(consumed & 63) * 8
            let id = virtio_read32(record)
            guard id < 64, virtio_read32(record + 4) == 8 else { regs = 0; return }
            let payload = base + 2048 + id * 8
            consume(virtio_read32(payload), virtio_read32(payload + 4))
            virtio_release(UInt64(base + 1028) + UInt64(available & 63) * 2, UInt16(id))
            consumed &+= 1
            available &+= 1
        }
        virtio_release(UInt64(base + 1026), available)
        virtio_fence()
        virtio_write32(regs + 0x50, 0)
    }
}
#endif

struct DisplayInput {
    #if arch(arm64)
    private var first = DisplayInputQueue()
    private var second = DisplayInputQueue()
    private var x = 512, y = 384
    private var held = false
    #else
    private var extended = false
    private var hasPointer = false
    #endif

    mutating func start() -> Bool {
        #if arch(arm64)
        var attached = 0
        for i in 0..<32 {
            let mmio = 0x0a00_0000 + UInt32(i * 0x200)
            guard virtio_read32(mmio) == 0x74726976, virtio_read32(mmio + 8) == 18 else { continue }
            if attached == 0 && first.attach(mmio, page: 1) { attached = 1 }
            else if attached == 1 && second.attach(mmio, page: 3) { attached = 2; break }
        }
        return attached == 2
        #else
        hasPointer = display_pointer_enable() != 0
        return hasPointer
        #endif
    }

    mutating func poll(_ key: (Int, Bool) -> Void, _ pointer: (Int, Int, Bool) -> Void) {
        #if arch(arm64)
        first.drain(&x, &y, &held, key, pointer)
        second.drain(&x, &y, &held, key, pointer)
        #else
        for _ in 0..<64 {
            let data = display_key()
            if data == 0 { break }
            let value = Int(data & 255)
            if value == 0xe0 { extended = true; continue }
            var code = value & 127
            if extended {
                extended = false
                switch code {
                case 0x1c: code = 28
                case 0x1d: code = 97
                case 0x47: code = 102 // home
                case 0x48: code = 103 // up
                case 0x4b: code = 105 // left
                case 0x4d: code = 106 // right
                case 0x4f: code = 107 // end
                case 0x50: code = 108 // down
                case 0x53: code = 111 // delete
                default: continue
                }
            }
            key(code, value < 128)
        }
        if hasPointer {
            for _ in 0..<64 {
                let event = display_pointer()
                if event == 0 { break }
                pointer(Int(event >> 16 & 65535) * 1024 / 65536,
                        Int(event >> 32 & 65535) * 768 / 65536, event & 32 != 0)
            }
        }
        #endif
    }
}
#endif
