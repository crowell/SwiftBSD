#if NETWORK && VIRTIO
// Legacy virtio-net, without checksum offload or merged buffers. RX and TX
// never share a DMA buffer. The kernel keeps all packet parsing off the DMA
// region and gives a descriptor back only after copying its completed frame.
struct NetworkDriver {
    #if arch(x86_64) && NATIVE_DISK && !XFCE
    private var intel = IntelE1000()
    var usingE1000: Bool { intel.attached }
    #endif
    private var device = VirtioDevice()
    private var rx = VirtQueue()
    private var tx = VirtQueue()
    private var busy = InlineArray<256, Bool>(repeating: false)
    private(set) var mac: UInt64 = 0
    private(set) var online = false

    mutating func markOffline() {
        #if arch(x86_64) && NATIVE_DISK && !XFCE
        if intel.attached { intel.stop() }
        #endif
        device.stop()
        online = false
    }

    private static let header = 10
    private static func buffer(_ id: UInt16, tx: Bool) -> UInt64 {
        VirtioDMA.network + 131072 + (UInt64(id) + (tx ? 256 : 0)) * 2048
    }

    mutating func start() -> Bool {
        let address: UInt32 = 1 << 5 // VIRTIO_NET_F_MAC
        guard device.open(kind: .network, supported: address, required: address) else {
            #if arch(x86_64) && NATIVE_DISK && !XFCE
            guard let physical = intel.start() else { return false }
            mac = physical
            online = true
            return true
            #else
            return false
            #endif
        }
        guard rx.setup(device, index: 0, dma: VirtioDMA.network),
              tx.setup(device, index: 1, dma: VirtioDMA.network + 65536),
              rx.count > 0, rx.count <= 256, tx.count > 0, tx.count <= 256 else { return false }
        for i in UInt32(0)..<6 { mac = mac << 8 | UInt64(device.configByte(i)) }
        guard mac != 0, mac & (1 << 40) == 0 else { return false }
        for id in 0..<rx.count {
            guard rx.enqueue(id, address: Self.buffer(id, tx: false), length: 2048, writable: true)
            else { return false }
        }
        guard device.start() else { return false }
        rx.notify(device)
        online = true
        return true
    }

    mutating func receive(_ packet: inout NetworkFrame) -> Bool {
        #if arch(x86_64) && NATIVE_DISK && !XFCE
        if intel.attached { return online && intel.receive(&packet) }
        #endif
        guard online, let completion = rx.pop() else {
            if rx.failed { online = false }
            return false
        }
        guard completion.id < rx.count else { online = false; return false }
        let address = Self.buffer(completion.id, tx: false)
        let length = Int(completion.length)
        packet.count = 0
        if length >= Self.header + 14 && length <= Self.header + packet.bytes.count {
            VirtioDMA.withBytes(address, length) { memory in
                guard memory[0] == 0, memory[1] == 0 else { return }
                packet.count = length - Self.header
                for i in 0..<packet.count { packet.bytes[i] = memory[Self.header + i] }
            }
        }
        guard rx.enqueue(completion.id, address: address, length: 2048, writable: true)
        else { online = false; return false }
        return true
    }

    // Each descriptor is already published. Notify the device once for
    // all buffers returned during this bounded receive pass.
    func replenish() {
        guard online else { return }
        #if arch(x86_64) && NATIVE_DISK && !XFCE
        if intel.attached { intel.replenish(); return }
        #endif
        rx.notify(device)
    }

    mutating func transmit(_ packet: NetworkFrame) -> Bool {
        guard online, packet.count >= 14, packet.count <= packet.bytes.count else { return false }
        #if arch(x86_64) && NATIVE_DISK && !XFCE
        if intel.attached { return intel.transmit(packet) }
        #endif
        while let completion = tx.pop() {
            guard completion.id < tx.count, busy[Int(completion.id)] else { online = false; return false }
            busy[Int(completion.id)] = false
        }
        if tx.failed { online = false; return false }
        for id in 0..<tx.count where !busy[Int(id)] {
            let address = Self.buffer(id, tx: true)
            let length = Self.header + packet.count
            VirtioDMA.withBytes(address, length) { memory in
                for i in 0..<Self.header { memory[i] = 0 }
                for i in 0..<packet.count { memory[Self.header + i] = packet.bytes[i] }
            }
            guard tx.enqueue(id, address: address, length: UInt32(length), writable: false)
            else { online = false; return false }
            busy[Int(id)] = true
            tx.notify(device)
            return true
        }
        return false
    }
}
#endif
