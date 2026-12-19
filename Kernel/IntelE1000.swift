#if arch(x86_64) && NETWORK && NATIVE_DISK && VIRTIO && !XFCE && hasFeature(Embedded)
// QEMU TCG's e1000 emulates an Intel 82540EM. Keep all DMA in the
// otherwise unused VirtIO NIC reservation. One packet per legacy
// descriptor, polled completions, no interrupt or checksum offloads.
struct IntelE1000 {
    private var selector: UInt32 = 0
    private var window: UInt64 = 0
    private var rx: UInt32 = 0
    private var tx: UInt32 = 0
    private var partial = false
    private(set) var attached = false

    private static let entries: UInt32 = 128
    private static let rxRing = VirtioDMA.network
    private static let txRing = rxRing + 4096

    private static func buffer(_ id: UInt32, transmit: Bool) -> UInt64 {
        precondition(id < entries)
        return rxRing + 8192 + UInt64(id + (transmit ? entries : 0)) * 2048
    }

    private static func config(_ device: UInt32, _ offset: UInt32) -> UInt32 {
        virtio_write32(0xcf8, device | offset)
        return virtio_read32(0xcfc)
    }

    private subscript(_ offset: UInt64) -> UInt32 {
        get {
            precondition(window != 0 && offset < 0x6000 && offset & 3 == 0)
            return storage_read32(window + offset)
        }
        nonmutating set {
            precondition(window != 0 && offset < 0x6000 && offset & 3 == 0)
            storage_write32(window + offset, newValue)
        }
    }

    // UTM's default adapter is assigned by firmware. Only take ownership
    // of a unique bus 0 function 0 e1000, with no MSI/MSI-X capabilities.
    // Never share the buffer pool with a failed or ambiguous virtio-net.
    private mutating func locate() -> Bool {
        guard selector == 0, x86_tcg_features() != 0 else { return false }
        for slot in UInt32(0)..<32 {
            let device = 0x8000_0000 | slot << 11
            switch Self.config(device, 0) {
            case 0x1000_1af4, 0x1041_1af4: return false
            case 0x100e_8086:
                guard selector == 0 else { return false }
                selector = device
            default: break
            }
        }
        guard selector != 0, Self.config(selector, 8) >> 8 == 0x020000,
              Self.config(selector, 12) & 0x00ff_0000 == 0,
              Self.config(selector, 4) & 0x0010_0000 == 0,
              let window = UserSpace.mapEthernet(Self.config(selector, 0x10)) else { return false }
        self.window = window
        return true
    }

    private func command(_ value: UInt16) -> Bool {
        virtio_write32(0xcf8, selector | 4)
        virtio_write16(0xcfc, value)
        return UInt16(truncatingIfNeeded: virtio_read32(0xcfc)) & 0x406 == value & 0x406
    }

    private func quiesce() {
        self[0xd8] = .max // IMC
        self[0x100] = 0   // RCTL
        self[0x400] = 0   // TCTL
        _ = self[0xc0]    // ICR
    }

    mutating func stop() {
        guard attached else { return }
        let saved = virtio_read32(0xcf8)
        defer { virtio_write32(0xcf8, saved) }
        quiesce()
        _ = command(UInt16(truncatingIfNeeded: Self.config(selector, 4)) & ~4)
        attached = false
    }

    mutating func start() -> UInt64? {
        let saved = virtio_read32(0xcf8)
        defer { virtio_write32(0xcf8, saved) }
        guard locate() else { return nil }
        // Mask INTx and enable memory decoding. Keep bus mastering
        // disabled while replacing any rings left behind by EFI.
        let idle = (UInt16(truncatingIfNeeded: Self.config(selector, 4)) | 0x402) & ~4
        guard command(idle) else { return nil }
        quiesce()
        let low = self[0x5400], high = self[0x5404] // RAL0, RAH0
        let address = (UInt64(high & 0xffff) << 32) | UInt64(low)
        guard address != 0, low & 1 == 0 else { return nil }
        self[0] = (self[0] & ~0x4000_0008) | 0x40 // SLU, no VLAN or link reset
        var timeout = DiskTimeout(2)
        while self[8] & 2 == 0 {
            if timeout.expired() { return nil }
            virtio_pause()
        }
        self[0x5400] = low
        self[0x5404] = high & 0xffff | 0x8000_0000 // address valid
        for id in UInt32(0)..<Self.entries {
            VirtioDMA.withBytes(Self.rxRing + 16 * UInt64(id), 16) {
                $0.storeWord(Self.buffer(id, transmit: false), at: 0)
                $0.storeWord(0, at: 8)
            }
            VirtioDMA.withBytes(Self.txRing + 16 * UInt64(id), 16) {
                $0.storeWord(Self.buffer(id, transmit: true), at: 0)
                $0.storeWord(1 << 32, at: 8) // DD, initially available
            }
        }
        for index in UInt64(0)..<2 {
            let base: UInt64 = 0x2800 + index * 0x1000
            self[base] = UInt32(base == 0x2800 ? Self.rxRing : Self.txRing)
            self[base + 4] = 0
            self[base + 8] = Self.entries * 16
            self[base + 16] = 0 // head
            self[base + 24] = 0 // tail
        }
        virtio_fence()
        guard command(idle | 4) else {
            _ = command(idle)
            return nil
        }
        self[0x2818] = Self.entries - 1
        self[0x410] = 8 | (8 << 10) | (6 << 20) // copper inter-packet gap
        self[0x400] = 0x0a | (15 << 4) | (63 << 12) // TX, short frame padding
        self[0x100] = 0x0400_8002 // RX, broadcast, 2048 bytes, strip FCS
        attached = true
        return address.byteSwapped >> 16
    }

    mutating func receive(_ frame: inout NetworkFrame) -> Bool {
        let descriptor = Self.rxRing + UInt64(rx) * 16
        let status = virtio_acquire(descriptor + 12)
        guard status & 1 != 0 else { return false }
        let length = Int(virtio_acquire(descriptor + 8))
        let end = status & 2 != 0
        frame.count = 0
        if !partial && end && status & 0xff00 == 0 && length >= 14 && length <= frame.bytes.count {
            VirtioDMA.withBytes(Self.buffer(rx, transmit: false), length) { bytes in
                for i in 0..<length { frame.bytes[i] = bytes[i] }
            }
            frame.count = length
        }
        partial = !end
        // Never follow a DMA-supplied address. Recreate this descriptor
        // from its ring position before publishing it back to hardware.
        VirtioDMA.withBytes(descriptor, 16) {
            $0.storeWord(Self.buffer(rx, transmit: false), at: 0)
            $0.storeWord(0, at: 8)
        }
        rx = (rx + 1) % Self.entries
        return true
    }

    func replenish() {
        virtio_fence()
        self[0x2818] = rx == 0 ? Self.entries - 1 : rx - 1
    }

    mutating func transmit(_ frame: NetworkFrame) -> Bool {
        let descriptor = Self.txRing + UInt64(tx) * 16
        let next = (tx + 1) % Self.entries
        // Leave one unused descriptor so a full ring never looks empty.
        guard virtio_acquire(descriptor + 12) & 1 != 0,
              virtio_acquire(Self.txRing + UInt64(next) * 16 + 12) & 1 != 0 else { return false }
        let address = Self.buffer(tx, transmit: true)
        VirtioDMA.withBytes(address, frame.count) { bytes in
            for i in 0..<frame.count { bytes[i] = frame.bytes[i] }
        }
        VirtioDMA.withBytes(descriptor, 16) {
            $0.storeWord(address, at: 0)
            $0.storeWord(0x0b00_0000 | UInt64(frame.count), at: 8) // EOP, IFCS, RS
        }
        virtio_fence()
        tx = next
        self[0x3818] = next
        return true
    }
}
#endif
