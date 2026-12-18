#if arch(x86_64) && NATIVE_DISK && VIRTIO && hasFeature(Embedded)
struct IntelRegisters {
    private let base, limit: UInt64
    init(_ path: IntelDiskPath) {
        base = IntelDiskPath.window + (path.address & 4095)
        limit = min(path.length, 256 << 10)
    }

    func contains(_ offset: UInt64) -> Bool { offset < limit && offset & 3 == 0 }

    subscript(_ offset: UInt64) -> UInt32 {
        get {
            precondition(contains(offset))
            return storage_read32(base + offset)
        }
        nonmutating set {
            precondition(contains(offset))
            storage_write32(base + offset, newValue)
        }
    }

    func wait(_ offset: UInt64, mask: UInt32, value: UInt32, seconds: UInt64 = 5) -> Bool {
        var timeout = DiskTimeout(seconds)
        repeat {
            let status = self[offset]
            if status == .max { return false }
            if status & mask == value { return true }
            virtio_pause()
        } while !timeout.expired()
        return false
    }
}

// A stalled TSC must not turn a device failure into an unbounded wait.
struct DiskTimeout {
    private let start, ticks: UInt64
    private var last: UInt64
    private var polls = 0
    private var stalled = 0

    init(_ seconds: UInt64) {
        start = clock_ticks()
        ticks = min(SystemInfo.frequency, 16_000_000_000) * seconds
        last = start
    }

    mutating func expired() -> Bool {
        polls += 1
        if polls < 1024 { return false }
        polls = 0
        let now = clock_ticks()
        stalled = now == last || ticks == 0 ? stalled + 1 : 0
        last = now
        return stalled >= 10_000 || (ticks != 0 && now &- start >= ticks)
    }
}

// Single synchronous request on a coherent, identity-DMA machine. There
// is no hotplug, DMA remapper or PCI resource allocator in this path.
struct IntelDisk {
    enum Command { case read, write, flush }
    private var sata = AHCI()
    private var nvme = NVMe()
    private var active = false
    private var capacity: UInt64 = 0
    let path: IntelDiskPath
    private let regs: IntelRegisters

    init(_ path: IntelDiskPath) {
        self.path = path
        regs = IntelRegisters(path)
    }

    private func config(_ offset: UInt32) -> UInt32 {
        virtio_write32(0xcf8, path.selector | offset)
        return virtio_read32(0xcfc)
    }

    // Never resize or move a BAR. Recheck firmware's location and device
    // class before taking ownership. Poll with INTx and MSI disabled.
    private func enable() -> Bool {
        let saved = virtio_read32(0xcf8)
        defer { virtio_write32(0xcf8, saved) }
        let sata = path.transport == .ahci
        guard path.transport != .virtio, config(0) & 0xffff != 0xffff,
              config(8) >> 8 == (sata ? 0x010601 : 0x010802),
              config(12) & 0x007f_0000 == 0 else { return false }
        let bar = config(sata ? 0x24 : 0x10)
        guard bar & 15 == 0 || (!sata && bar & 15 == 4) else { return false }
        let high = bar & 4 == 0 ? UInt64(0) : UInt64(config(0x14)) << 32
        guard high | UInt64(bar & ~15) == path.address else { return false }
        if config(4) & 0x0010_0000 != 0 {
            var cap = config(0x34) & 255
            for _ in 0..<48 where cap != 0 {
                guard cap >= 0x40, cap & 3 == 0 else { return false }
                let item = config(cap)
                if (item & 255 == 0x11 && item & 0x8000_0000 != 0) ||
                   (item & 255 == 5 && item & 0x0001_0000 != 0) { return false }
                cap = (item >> 8) & 255
            }
            guard cap == 0 else { return false }
        }
        let command = UInt16(truncatingIfNeeded: config(4))
        virtio_write16(0xcfc, command | 0x406)
        return config(4) & 0x406 == 0x406
    }

    mutating func start() -> UInt64? {
        guard enable() else { return nil }
        active = true
        let count = path.transport == .ahci ? sata.start(regs, port: path.unit)
                                             : nvme.start(regs, namespace: path.unit)
        guard let count, count >= 1024, count < 1 << 48 else { return nil }
        capacity = count
        return count
    }

    mutating func stop() {
        if !active { return }
        active = false
        let saved = virtio_read32(0xcf8)
        defer { virtio_write32(0xcf8, saved) }
        let command = UInt16(truncatingIfNeeded: config(4))
        virtio_write16(0xcfc, command & ~4)
        _ = config(4)
    }

    mutating func issue(_ command: Command, sector: UInt64, length: Int, payload: UInt64) -> Bool {
        guard active, sector < capacity else { return false }
        if command == .flush {
            guard length == 0, sector == 0 else { return false }
        } else {
            guard length > 0, length <= 131072, length % 512 == 0,
                  UInt64(length / 512) <= capacity - sector,
                  payload >= VirtioDMA.storage + 65536, payload & 4095 == 0,
                  payload <= VirtioDMA.network - UInt64(length) else { return false }
        }
        if path.transport == .ahci {
            return sata.issue(regs, command, sector: sector, length: length, payload: payload)
        }
        return nvme.issue(regs, command, sector: sector, length: length, payload: payload)
    }
}
#endif
