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
    let kind = Kind.block
    let dma: UInt64 = 0
    let size: UInt32
    func select(_ index: UInt16) -> UInt32 { size }
    func bind(_ address: UInt64, count: UInt32) -> Bool { count == size }
    func notify(_ index: UInt16) {}
}

@main struct VirtQueueTests {
    static func request(_ queue: inout VirtQueue, second: Bool, length: UInt32 = 512) -> Bool {
        queue.request(header: second ? 65568 : 65536, data: second ? 135168 : 69632,
                      length: length, writable: true, paired: second)
    }
    static func complete(_ i: UInt16, _ id: UInt32, _ length: UInt32) {
        VirtioDMA.withBytes(4100 + UInt64(i % 8) * 8, 8) {
            $0.storeWord(UInt64(id) | UInt64(length) << 32, at: 0)
        }
        virtio_release(4098, i &+ 1)
    }
    static func main() {
        var small = VirtQueue()
        precondition(small.setup(VirtioDevice(size: 4), index: 0, dma: 0))
        precondition(request(&small, second: false) && !request(&small, second: true))

        var queue = VirtQueue()
        precondition(queue.setup(VirtioDevice(size: 8), index: 0, dma: 0))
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
            precondition(queue.pop()?.id == 3 && !request(&queue, second: false))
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
        print("Virtio paired reads, rollover and malformed completion checks passed")
    }
}
