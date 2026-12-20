#if arch(arm64) && GRAPHICS && XFCE && FRAMEBUFFER && !GOP
// A single devctl reader and one coalesced connector event. Like FreeBSD
// kern_devctl.c, a short read consumes the record. The recipient reprobes
// the connector, so intermediate sizes during a drag can be discarded.
enum DisplayEvents {
    private static let notice = "!system=DRM subsystem=CONNECTOR type=HOTPLUG cdev=dri/card0 connector=1\n"
    private nonisolated(unsafe) static var reader: Int?
    private nonisolated(unsafe) static var pending = false
    private nonisolated(unsafe) static var enabled = false
    private nonisolated(unsafe) static var lastPoll: UInt64 = 0
    private nonisolated(unsafe) static var last = VirtioGPU.Mode.initial

    static var capacity: UInt64 { unsafe enabled ? 1 : 0 }
    static var ready: Bool { unsafe pending }

    static func configure(_ on: Bool) {
        unsafe enabled = on
        unsafe pending = false
    }
    static func open(_ slot: Int) -> Bool {
        guard unsafe reader == nil else { return false }
        unsafe reader = slot
        return true
    }
    static func close(_ slot: Int) {
        if unsafe reader == slot { unsafe reader = nil }
    }
    static func poll() -> Bool {
        guard unsafe enabled, KMS.available else { return false }
        let now = clock_ticks()
        guard unsafe now &- lastPoll >= SystemInfo.frequency / 20 else { return false }
        unsafe lastPoll = now
        let mode = VirtioGPU.preferred
        guard unsafe mode != last else { return false }
        unsafe last = mode
        unsafe pending = true
        return true
    }
    static func read(_ address: UInt64, _ count: UInt64) -> ResultCode {
        guard count != 0 else { return .value(0) }
        guard ready else { return .error(35) }
        let text = notice.utf8Span.span
        let n = min(count, UInt64(text.count))
        guard UserSpace.write(address, n, { data in
            for i in 0..<data.count { data[i] = text[i] }
        }) else { return .error(14) }
        unsafe pending = false
        return .value(n)
    }
}
#endif
