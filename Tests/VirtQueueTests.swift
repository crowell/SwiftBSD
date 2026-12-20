// Exercise the production split ring against an in-memory device. This
// device can return heads out of order and emit malformed completions.
enum VirtioDMA {
    static var memory = [UInt8](repeating: 0, count: 65536)
    static func withBytes(_ address: UInt64, _ count: Int,
                          _ body: (inout MutableSpan<UInt8>) -> Void) {
        let start = Int(address)
        var data = memory.mutableSpan._consumingExtracting(start..<(start + count))
        body(&data)
    }
}

func virtio_release(_ address: UInt64, _ value: UInt16) {
    VirtioDMA.withBytes(address, 2) {
        $0[0] = UInt8(truncatingIfNeeded: value)
        $0[1] = UInt8(value >> 8)
    }
}

func virtio_acquire(_ address: UInt64) -> UInt16 {
    VirtioDMA.memory.span.bytes.load(fromByteOffset: Int(address), as: UInt16.self)
}

extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ word: UInt64, at n: Int) {
        for i in 0..<8 { self[n + i] = UInt8(truncatingIfNeeded: word >> (8 * i)) }
    }
}

extension Span where Element == UInt8 {
    func littleWord(at n: Int) -> UInt64 { bytes.load(fromByteOffset: n, as: UInt64.self) }
}

struct VirtioDevice {
    enum Kind { case block, network }
    let kind: Kind
    let dma: UInt64 = 0
    let size: UInt32
    init(kind: Kind = .block, size: UInt32) {
        self.kind = kind
        self.size = size
    }
    func select(_ index: UInt16) -> UInt32 { size }
    func bind(_ address: UInt64, count: UInt32) -> Bool { count == size }
    func notify(_ index: UInt16) {}
}

@main struct VirtQueueTests {
    static func request(_ queue: inout VirtQueue, second: Bool, length: UInt32 = 512,
                        writable: Bool = true) -> Bool {
        queue.request(header: second ? 65568 : 65536, data: second ? 135168 : 69632,
                      length: length, writable: writable, paired: second)
    }
    static func complete(_ i: UInt16, _ id: UInt32, _ length: UInt32) {
        VirtioDMA.withBytes(4100 + UInt64(i % 8) * 8, 8) {
            $0.storeWord(UInt64(id) | UInt64(length) << 32, at: 0)
        }
        virtio_release(4098, i &+ 1)
    }
    static func descriptorAddress(_ id: Int) -> UInt64 {
        var address: UInt64 = 0
        VirtioDMA.withBytes(UInt64(id * 16), 8) { address = $0.span.littleWord(at: 0) }
        return address
    }
    static func distinctWriteBuffers() -> Bool {
        descriptorAddress(0) == 65536 && descriptorAddress(3) == 65568 &&
        descriptorAddress(1) == 69632 && descriptorAddress(4) == 135168 &&
        descriptorAddress(2) == 65552 && descriptorAddress(5) == 65584
    }
    static func main() {
        var multi = VirtQueue()
        precondition(multi.setup(VirtioDevice(size: 16), index: 0, dma: 0))
        func submit(_ cpu: Int) -> Bool {
            multi.submitBlock(cpu: cpu, header: 65536 + UInt64(cpu) * 32,
                              data: 69632 + UInt64(cpu) * 131072, length: 32768, writable: cpu % 2 == 0)
        }
        precondition(submit(0) && !request(&multi, second: true))
        precondition(submit(3) && submit(1) && submit(2) && !submit(1) && !submit(4))
        precondition(!request(&multi, second: false))
        complete(0, 6, 32769)
        precondition(multi.pop()?.id == 6 && submit(2) && !submit(0))
        for (index, cpu) in [3, 1, 2, 0].enumerated() {
            complete(UInt16(index + 1), UInt32(3 * cpu), cpu % 2 == 0 ? 32769 : 1)
            precondition(multi.pop()?.id == UInt16(3 * cpu))
        }
        precondition(request(&multi, second: false) && !submit(3))
        // Deliver three validation buffers and a regular CPU request
        // out of order. A used head can only return its own chain.
        var grouped = VirtQueue()
        precondition(grouped.setup(VirtioDevice(size: 32), index: 0, dma: 0))
        func read(_ slot: Int, _ writable: Bool = true) -> Bool {
            grouped.submitBlock(cpu: slot, header: 65536 + UInt64(slot) * 32,
                                data: 69632 + UInt64(slot) * 131072,
                                length: slot == 6 ? 81920 : 512, writable: writable)
        }
        precondition(!read(4, false) && !read(7))
        precondition(read(4) && read(5) && read(6) && read(2) && !read(5))
        for (index, slot) in [6, 5, 2, 4].enumerated() {
            complete(UInt16(index), UInt32(3 * slot), slot == 6 ? 81921 : 513)
            precondition(grouped.pop()?.id == UInt16(3 * slot))
        }
        precondition(request(&grouped, second: false))

        var small = VirtQueue()
        precondition(small.setup(VirtioDevice(size: 4), index: 0, dma: 0))
        precondition(request(&small, second: false) && !request(&small, second: true))
        var network = VirtQueue()
        precondition(network.setup(VirtioDevice(kind: .network, size: 8), index: 0, dma: 0))
        precondition(!request(&network, second: false))
        precondition(network.enqueue(0, address: 135168, length: 512, writable: false))

        var queue = VirtQueue()
        precondition(queue.setup(VirtioDevice(size: 8), index: 0, dma: 0))
        precondition(!queue.enqueue(0, address: 69632, length: 512, writable: false))
        precondition(!request(&queue, second: true))
        // Cross UInt16 ring rollover with the second read completing first.
        var i: UInt16 = 0
        for _ in 0..<32770 {
            precondition(request(&queue, second: false))
            precondition(!request(&queue, second: true, length: 1024))
            precondition(request(&queue, second: true))
            precondition(!request(&queue, second: true))
            precondition(virtio_acquire(132 + UInt64(i % 8) * 2) == 0)
            precondition(virtio_acquire(134 + UInt64(i % 8) * 2) == 3)
            complete(i, 3, 513)
            complete(i &+ 1, 0, 513)
            precondition(queue.pop()?.id == 3 && !request(&queue, second: false) &&
                         !request(&queue, second: true))
            precondition(queue.pop()?.id == 0 && queue.pop() == nil && !queue.failed)
            i &+= 2
        }
        for (id, length) in [(3, 513), (1, 513), (0, 514), (8, 1)] {
            var bad = VirtQueue()
            precondition(bad.setup(VirtioDevice(size: 8), index: 0, dma: 0))
            precondition(request(&bad, second: false) && request(&bad, second: true))
            complete(0, 3, 513)
            complete(1, UInt32(id), UInt32(length))
            precondition(bad.pop()?.id == 3 && bad.pop() == nil && bad.failed)
        }
        var writes = VirtQueue()
        precondition(writes.setup(VirtioDevice(size: 8), index: 0, dma: 0))
        precondition(request(&writes, second: false, writable: false))
        precondition(!request(&writes, second: true, writable: true))
        precondition(!request(&writes, second: true, length: 1024, writable: false))
        precondition(request(&writes, second: true, writable: false))
        precondition(distinctWriteBuffers())
        complete(0, 3, 1)
        precondition(writes.pop()?.id == 3 &&
                     !request(&writes, second: false, writable: false) &&
                     !request(&writes, second: true, writable: false))
        complete(1, 0, 1)
        precondition(writes.pop()?.id == 0 && writes.pop() == nil && !writes.failed)
        precondition(request(&writes, second: false, writable: false))
        complete(2, 0, 2) // A write completion may contain only its status byte.
        precondition(writes.pop() == nil && writes.failed)
        print("Virtio paired reads/writes, rollover and malformed completion checks passed")
    }
}
