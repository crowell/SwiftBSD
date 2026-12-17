#if arch(arm64) && hasFeature(Embedded)
// Hypervisor.framework does not always expose the ARM RNDR instruction.
// Keep the same fail-closed contract for all callers, including execve.
func cpu_random() -> UInt64 {
    let native = native_random()
    #if VIRTIO
    if native == 0 { return Entropy.word() }
    #endif
    return native
}

#if VIRTIO
private struct Entropy {
    // Called only from the serialized kernel, after installing the MMU.
    nonisolated(unsafe) private static var shared = Entropy()
    private var device = VirtioDevice()
    private var queue = VirtQueue()
    private var started = false
    private var failed = false
    private var available = 0
    private let payload = VirtioDMA.entropy + 65536

    static func word() -> UInt64 { unsafe shared.next() }

    private mutating func refill() -> Bool {
        if !started {
            guard device.open(kind: .entropy, supported: 0, required: 0),
                  queue.setup(device, index: 0, dma: VirtioDMA.entropy), device.start()
            else { return false }
            started = true
            Console.write("virtio-rng online\n")
        }
        let start = clock_ticks()
        let limit = clock_frequency()
        guard queue.enqueue(0, address: payload, length: 4096, writable: true) else { return false }
        queue.notify(device)
        repeat {
            if let result = queue.pop() {
                guard result.id == 0, result.length >= 8, result.length <= 4096 else { return false }
                available = Int(result.length) & ~7
                return true
            }
            virtio_pause()
        } while !queue.failed && clock_ticks() &- start < limit
        return false
    }

    private mutating func next() -> UInt64 {
        if failed { return 0 }
        if available == 0 && !refill() {
            device.stop()
            failed = true
            return 0
        }
        available -= 8
        var result: UInt64 = 0
        VirtioDMA.withBytes(payload + UInt64(available), 8) {
            result = $0.span.littleWord(at: 0)
            $0.update(repeating: 0)
        }
        return result
    }
}
#endif
#endif
