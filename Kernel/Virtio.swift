#if VIRTIO
#if hasFeature(Embedded)
// Single CPU, coherent DMA, no device interrupts. Only the QEMU test
// machines map these supervisor-only identity regions and device registers.
enum VirtioDMA {
    // After the first 17 pairs of leaf tables, before the firmware scratch area.
    #if arch(x86_64)
    static let storage: UInt64 = 0x1540_0000
    #else
    static let storage: UInt64 = 0x4540_0000
    #endif
    static let network = storage + (4 << 20)

    static let entropy = network + (4 << 20)

    // The sole Swift pointer conversion. Callers must own the buffer for
    // the duration of this closure and finish before publishing the head.
    static func withBytes(_ address: UInt64, _ count: Int,
                          _ body: (inout MutableSpan<UInt8>) -> Void) {
        let end = entropy + (4 << 20)
        precondition(address >= storage && address < end && count > 0 && count <= end - address)
        let p = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(address))!
        let buffer = unsafe UnsafeMutableBufferPointer(start: p, count: count)
        var bytes = unsafe buffer.mutableSpan
        body(&bytes)
    }
}

struct VirtioDevice {
    enum Kind: UInt32 { case network = 1, block = 2, entropy = 4 }
    private var base: UInt32 = 0
    private(set) var features: UInt32 = 0
    fileprivate private(set) var kind = Kind.block
    fileprivate var dma: UInt64 { switch kind {
        case .block: VirtioDMA.storage
        case .network: VirtioDMA.network
        case .entropy: VirtioDMA.entropy
        } }

    #if arch(x86_64)
    private static func locate(_ kind: Kind) -> UInt32? {
        // Only QEMU TCG, bus 0, function 0. Disk selection stays pinned
        // to slot 5 so we never claim another disk, e.g. the UEFI volume.
        guard kind != .entropy, x86_tcg_features() != 0 else { return nil }
        let preferred: UInt32 = kind == .block ? 0x8000_2800 : 0x8000_3000
        let saved = virtio_read32(0xcf8)
        defer { virtio_write32(0xcf8, saved) }
        func read(_ selector: UInt32, _ offset: UInt32) -> UInt32 {
            virtio_write32(0xcf8, selector | offset)
            return virtio_read32(0xcfc)
        }
        func matches(_ slot: UInt32) -> Bool {
            read(slot, 0) == (kind == .block ? 0x1001_1af4 : 0x1000_1af4) &&
                read(slot, 8) & 255 == 0 && read(slot, 0x2c) >> 16 == kind.rawValue
        }
        let selector: UInt32
        if matches(preferred) {
            selector = preferred
        } else {
            // UTM can assign the NIC a different slot. Prefer slot 6 when
            // present. Otherwise require exactly one legacy virtio-net
            // identity before changing any device's PCI command register.
            guard kind == .network else { return nil }
            var found: UInt32?
            for slot in UInt32(0)..<32 where slot != 6 {
                let candidate = 0x8000_0000 | slot << 11
                if matches(candidate) {
                    guard found == nil else { return nil }
                    found = candidate
                }
            }
            guard let found else { return nil }
            selector = found
        }
        func config(_ offset: UInt32) -> UInt32 { read(selector, offset) }
        let bar = config(0x10)
        guard bar & 3 == 1, bar >= 0x1001, bar < 0xffc0 else { return nil }
        // MSI-X changes the legacy config layout. Require firmware to
        // have left both message-signalled interrupt mechanisms disabled.
        var cap = config(0x34) & 255
        for _ in 0..<48 where cap != 0 {
            guard cap >= 0x40, cap & 3 == 0 else { return nil }
            let item = config(cap)
            if (item & 255 == 0x11 && item & 0x8000_0000 != 0) ||
               (item & 255 == 5 && item & 0x0001_0000 != 0) { return nil }
            cap = (item >> 8) & 255
        }
        guard cap == 0 else { return nil }
        let command = UInt16(truncatingIfNeeded: config(4)) | 0x405 // I/O, master, mask INTx
        virtio_write16(0xcfc, command)
        guard config(4) & 0x405 == 0x405 else { return nil }
        return bar & ~3
    }
    private var status: UInt8 {
        get { virtio_read8(base + 18) }
        nonmutating set { virtio_write8(base + 18, newValue) }
    }
    #else
    private static func locate(_ kind: Kind) -> UInt32? {
        var result: UInt32?
        for slot in 0..<32 {
            let port = 0x0a00_0000 + UInt32(slot) * 512
            guard virtio_read32(port) == 0x7472_6976, virtio_read32(port + 4) == 1,
                  virtio_read32(port + 8) == kind.rawValue,
                  virtio_read32(port + 12) == 0x554d_4551 else { continue }
            guard result == nil else { return nil }
            result = port
        }
        return result
    }
    private var status: UInt8 {
        get { UInt8(truncatingIfNeeded: virtio_read32(base + 0x70)) }
        nonmutating set { virtio_write32(base + 0x70, UInt32(newValue)) }
    }
    #endif

    mutating func open(kind: Kind, supported: UInt32, required: UInt32) -> Bool {
        guard base == 0, let port = Self.locate(kind) else { return false }
        self.kind = kind
        base = port
        status = 0
        for _ in 0..<1024 {
            if status == 0 { break }
            virtio_pause()
        }
        guard status == 0 else { return false }
        status = 1  // ACKNOWLEDGE
        status = 3  // DRIVER
        #if arch(x86_64)
        features = supported & virtio_read32(base)
        #else
        virtio_write32(base + 0x14, 0)
        features = supported & virtio_read32(base + 0x10)
        #endif
        guard features & required == required else { return false }
        #if arch(x86_64)
        virtio_write32(base + 4, features)
        #else
        virtio_write32(base + 0x24, 0)
        virtio_write32(base + 0x20, features)
        virtio_write32(base + 0x28, 4096)
        #endif
        return status == 3
    }

    func configByte(_ offset: UInt32) -> UInt8 {
        precondition(base != 0 && offset < 8)
        #if arch(x86_64)
        return virtio_read8(base + 20 + offset)
        #else
        return virtio_read8(base + 0x100 + offset)
        #endif
    }

    fileprivate func select(_ index: UInt16) -> UInt32 {
        guard base != 0, status == 3 else { return 0 }
        #if arch(x86_64)
        virtio_write16(base + 14, index)
        guard virtio_read32(base + 8) == 0 else { return 0 }
        return UInt32(virtio_read16(base + 12))
        #else
        virtio_write32(base + 0x30, UInt32(index))
        guard virtio_read32(base + 0x40) == 0 else { return 0 }
        // MMIO advertises a ceiling. Unlike PCI, it lets us choose a
        // smaller split ring before publishing the page frame number.
        let maximum = virtio_read32(base + 0x34)
        guard maximum > 0, maximum <= 32768, maximum & (maximum - 1) == 0 else { return 0 }
        return min(maximum, 256)
        #endif
    }

    fileprivate func bind(_ address: UInt64, count: UInt32) -> Bool {
        let page = UInt32(address >> 12)
        virtio_fence()
        #if arch(x86_64)
        virtio_write32(base + 8, page)
        return virtio_read32(base + 8) == page
        #else
        virtio_write32(base + 0x38, count)
        virtio_write32(base + 0x3c, 4096)
        virtio_write32(base + 0x40, page)
        return virtio_read32(base + 0x40) == page
        #endif
    }

    func start() -> Bool {
        guard base != 0, status == 3 else { return false }
        virtio_fence()
        status = 7  // DRIVER_OK
        return status == 7
    }

    func stop() {
        if base != 0 { status = 0 }
    }

    fileprivate func notify(_ index: UInt16) {
        guard base != 0 else { return }
        virtio_fence()
        #if arch(x86_64)
        virtio_write16(base + 16, index)
        #else
        virtio_write32(base + 0x50, UInt32(index))
        #endif
    }
}

#endif

// Legacy split ring. Queue memory and data buffers occupy disjoint
// 64 KiB-aligned regions. Only the driver writes descriptors and avail.
struct VirtQueue {
    private(set) var count: UInt16 = 0
    private(set) var failed = false
    private var index: UInt16 = 0
    private var descriptors: UInt64 = 0
    private var available: UInt64 = 0
    private var used: UInt64 = 0
    private var firstBuffer: UInt64 = 0
    private var end: UInt64 = 0
    private var sent: UInt16 = 0
    private var received: UInt16 = 0
    // Zero means free. Otherwise store the maximum writable length + 1,
    // including the valid case of a transmit buffer with no writable bytes.
    private var pending = InlineArray<256, UInt32>(repeating: 0)
    // A block pair owns two disjoint three-descriptor chains. Keep the
    // first request's shape until both heads complete; a write has only a
    // one-byte writable status, so pending[0] cannot encode its data length.
    private var blockLength: UInt32 = 0
    private var blockWritable = false
    private var blockPaired = false
    private var blockQueue = false
    private var independent = false

    mutating func setup(_ device: VirtioDevice, index: UInt16, dma: UInt64) -> Bool {
        let queues: UInt16 = device.kind == .network ? 2 : 1
        guard count == 0, index < queues, dma == device.dma + UInt64(index) * 65536 else { return false }
        let n = device.select(index)
        guard n >= 4, n <= 256, n & (n - 1) == 0 else { return false }
        self.index = index
        descriptors = dma
        available = dma + UInt64(n) * 16
        used = (available + UInt64(n) * 2 + 6 + 4095) & ~4095
        firstBuffer = device.dma + UInt64(queues) * 65536
        end = device.dma + (4 << 20)
        VirtioDMA.withBytes(dma, 65536) { $0.update(repeating: 0) }
        virtio_release(available, 1) // VRING_AVAIL_F_NO_INTERRUPT
        guard device.bind(dma, count: n) else { return false }
        blockQueue = device.kind == .block
        count = UInt16(n)
        return true
    }

    private func descriptor(_ id: UInt16, address: UInt64, length: UInt32,
                            writable: Bool, next: UInt16? = nil) -> Bool {
        guard !failed, id < count, pending[Int(id)] == 0,
              address >= firstBuffer, address < end, length > 0, length <= end - address,
              (next ?? 0) < count else { return false }
        let flags: UInt64 = (next == nil ? 0 : 1) | (writable ? 2 : 0)
        VirtioDMA.withBytes(descriptors + UInt64(id) * 16, 16) {
            $0.storeWord(address, at: 0)
            $0.storeWord(UInt64(length) | (flags << 32) | (UInt64(next ?? 0) << 48), at: 8)
        }
        return true
    }

    private mutating func publish(_ id: UInt16, writableBytes: UInt32) {
        pending[Int(id)] = writableBytes + 1
        virtio_release(available + 4 + UInt64(sent % count) * 2, id)
        sent &+= 1
        virtio_release(available + 2, sent)
    }

    mutating func enqueue(_ id: UInt16, address: UInt64, length: UInt32, writable: Bool) -> Bool {
        guard !blockQueue else { return false }
        guard descriptor(id, address: address, length: length, writable: writable) else { return false }
        publish(id, writableBytes: writable ? length : 0)
        return true
    }

    // Block chains use descriptors 0...2, plus 3...5 for an optional
    // paired request. Both heads stay reserved until their completions
    // arrive; each has its own header, payload and status buffer.
    mutating func request(header: UInt64, data: UInt64, length: UInt32, writable: Bool,
                          paired: Bool = false) -> Bool {
        guard blockQueue else { return false }
        let head: UInt16 = paired ? 3 : 0
        if paired {
            guard !independent, length > 0, length <= 65536, count >= 6,
                  !blockPaired, sent &- received == 1, pending[0] != 0,
                  blockLength == length, blockWritable == writable else { return false }
        } else if sent != received { return false }
        guard chain(head, header, data, length, writable) else { return false }
        if !paired {
            independent = false
            blockLength = length
            blockWritable = writable
            blockPaired = false
        } else { blockPaired = true }
        publish(head, writableBytes: writable ? length + 1 : 1)
        return true
    }

    private func chain(_ head: UInt16, _ header: UInt64, _ data: UInt64,
                       _ length: UInt32, _ writable: Bool) -> Bool {
        descriptor(head, address: header, length: 16, writable: false,
                   next: length == 0 ? head + 2 : head + 1) &&
        descriptor(head + 2, address: header + 16, length: 1, writable: true) &&
        (length == 0 || descriptor(head + 1, address: data, length: length,
                                   writable: writable, next: head + 2))
    }

    // Each CPU owns a fixed three-descriptor chain. A used entry returns
    // only that chain, even if the device completed another request first.
    mutating func submitBlock(cpu: Int, header: UInt64, data: UInt64, length: UInt32,
                              writable: Bool) -> Bool {
        // Slots 0...3 belong to individual CPUs. A larger ring can
        // also host a three-way read in slots 4...6. Those slots never
        // accept writes and cannot overlap the four ordinary chains.
        let dedicated = (4...6).contains(cpu) && count >= 21 && writable
        guard blockQueue, (0..<4).contains(cpu) || dedicated, count >= 12, length <= 131072,
              length % 512 == 0, length > 0 || !writable, sent == received || independent
        else { return false }
        let head = UInt16(cpu * 3)
        guard chain(head, header, data, length, writable) else { return false }
        independent = true
        publish(head, writableBytes: writable ? length + 1 : 1)
        return true
    }

    func notify(_ device: VirtioDevice) {
        guard !failed, count != 0, descriptors == device.dma + UInt64(index) * 65536 else { return }
        device.notify(index)
    }

    mutating func pop() -> (id: UInt16, length: UInt32)? {
        guard !failed, count != 0 else { return nil }
        let ready = virtio_acquire(used + 2) &- received
        guard ready != 0 else { return nil }
        guard ready <= sent &- received else { failed = true; return nil }
        var completion: UInt64 = 0
        VirtioDMA.withBytes(used + 4 + UInt64(received % count) * 8, 8) {
            completion = $0.span.littleWord(at: 0)
        }
        let length = UInt32(completion >> 32)
        guard let id = UInt16(exactly: completion & 0xffff_ffff), id < count,
              length < pending[Int(id)] else { failed = true; return nil }
        pending[Int(id)] = 0
        received &+= 1
        return (id, length)
    }
}
#endif
