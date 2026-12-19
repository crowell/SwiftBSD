#if NATIVE_DISK && !XFCE && hasFeature(Embedded)
// A single boot CPU owns the host controller. Poll only from synchronized
// text/graphics input paths after the EFI driver has relinquished the bus.
enum USBHost {
    #if arch(x86_64)
    private nonisolated(unsafe) static var ehci = EHCI()
    private static func enable(_ selector: UInt64, bar: UInt64) -> Bool {
        let saved = virtio_read32(0xcf8)
        defer { virtio_write32(0xcf8, saved) }
        func read(_ offset: UInt32) -> UInt32 {
            virtio_write32(0xcf8, 0x8000_0000 | UInt32(selector & 65535) << 8 | offset)
            return virtio_read32(0xcfc)
        }
        guard read(8) >> 8 == (selector & 65536 != 0 ? 0x0c0320 : 0x0c0330) else { return false }
        let low = read(16)
        let high = low & 4 != 0 ? UInt64(read(20)) << 32 : 0
        guard low & 3 == 0, UInt64(low & ~15) | high == bar else { return false }
        let command = UInt16(truncatingIfNeeded: read(4))
        virtio_write16(0xcfc, command | 0x406)
        return read(4) & 0x406 == 0x406
    }
    #endif

    private nonisolated(unsafe) static var xhci = XHCI()
    private nonisolated(unsafe) static var active = false

    enum Controller { case xhci, ehci }
    static var controller: Controller? {
        guard unsafe active else { return nil }
        #if arch(x86_64)
        if unsafe ehci.attached { return .ehci }
        #endif
        return .xhci
    }

    @discardableResult
    static func start() -> Bool {
        let bar = unsafe BootIdentity.usbBar
        guard bar != 0, bar < 1 << 48, bar & 4095 == 0 else { return false }
        #if arch(x86_64)
        let selector = unsafe BootIdentity.usbSelector
        guard enable(selector, bar: bar) else { return false }
        if selector & 65536 != 0 {
            let keyboard = unsafe ehci.start(UserSpace.usbWindow)
            unsafe active = ehci.attached
            if unsafe active { Console.write("USB: EHCI input attached\n") }
            return keyboard
        }
        #else
        // EDK2 disables memory decode and bus mastering at ExitBootServices.
        // Recheck the same endpoint and BAR before re-enabling them.
        guard Platform.usbConfig != nil else { return false }
        let config = UInt32(UserSpace.usbWindow + 16384)
        let id = virtio_read32(config)
        let low = virtio_read32(config + 16)
        let high = low & 4 != 0 ? UInt64(virtio_read32(config + 20)) << 32 : 0
        guard id == 0x000d_1b36 || id == 0x0194_1033, virtio_read32(config + 8) >> 8 == 0x0c0330,
              low & 3 == 0, high | UInt64(low & ~15) == bar else { return false }
        let command = virtio_read32(config + 4) & 0xffff
        virtio_write32(config + 4, command | 0x406)
        virtio_fence()
        guard virtio_read32(config + 4) & 0x406 == 0x406 else { return false }
        #endif
        let keyboard = unsafe xhci.start(UserSpace.usbWindow)
        unsafe active = xhci.attached
        if unsafe active { Console.write("USB: xHCI input attached\n") }
        return keyboard
    }

    static func poll() {
        guard unsafe active else { return }
        #if arch(x86_64)
        if unsafe BootIdentity.usbSelector & 65536 != 0 {
            unsafe ehci.poll()
            return
        }
        #endif
        unsafe xhci.poll()
    }
}
#endif
