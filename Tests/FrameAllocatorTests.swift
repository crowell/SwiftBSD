@main
struct FrameAllocatorTests {
    static func main() {
        var pool = FrameAllocator()
        var allocated = Set<Int>()
        for _ in 0..<FrameAllocator.capacity {
            let index = pool.take()!
            precondition(index >= 0 && index < FrameAllocator.capacity)
            precondition(allocated.insert(index).inserted)
        }
        precondition(pool.free == 0 && pool.take() == nil)
        // The first mapping paid for the frame. Even at exhaustion,
        // read-only aliases can be inherited without taking COW credits.
        for _ in 1..<Int(ProcessCapacity.count) { pool.retainReadOnly(0) }
        for _ in 1..<Int(ProcessCapacity.count) {
            precondition(pool.shared(0))
            pool.release(0)
            precondition(pool.free == 0 && pool.take() == nil)
        }
        precondition(pool.sealed(0) && !pool.shared(0))
        pool.unseal(0)
        precondition(!pool.sealed(0))
        pool.seal(0)
        for i in stride(from: 0, to: FrameAllocator.capacity, by: 3) {
            pool.release(i)
            allocated.remove(i)
        }
        precondition(allocated.count + pool.free == FrameAllocator.capacity)
        while let index = pool.take() { precondition(allocated.insert(index).inserted) }
        precondition(allocated.count == FrameAllocator.capacity)
        for index in allocated { pool.release(index) }
        precondition(pool.free == FrameAllocator.capacity)
        reservations(&pool)
        for _ in 0..<FrameAllocator.capacity { pool.reserveZero() }
        precondition(pool.free == 0 && pool.take() == nil)
        pool.releaseZero()
        let privatePage = pool.take()!
        precondition(pool.take() == nil)
        for _ in 1..<FrameAllocator.capacity { pool.releaseZero() }
        pool.release(privatePage)
        precondition(pool.deferred == 0 && pool.free == FrameAllocator.capacity)
        print("Physical frame allocation, sharing, exhaustion and reuse tests passed")
    }

    static func reservations(_ pool: inout FrameAllocator) {
        let capacity = FrameAllocator.capacity
        let original = pool.take()!
        precondition(!pool.shared(original))
        let slots = Int(ProcessCapacity.count)
        for owners in 2...slots {
            pool.retain(original)
            precondition(pool.shared(original) && pool.free == capacity - owners)
        }

        // Consume all unreserved memory. The remaining physical frames are
        // available only after the respective shared mappings are released.
        var live = Set([original])
        while let frame = pool.take() { precondition(live.insert(frame).inserted) }
        precondition(pool.free == 0 && live.count == capacity - (slots - 1))
        for remaining in stride(from: slots - 1, through: 1, by: -1) {
            pool.release(original)
            precondition(pool.free == 1 && pool.shared(original) == (remaining > 1))
            let privateFrame = pool.take()!
            precondition(live.insert(privateFrame).inserted)
            precondition(!pool.shared(privateFrame) && pool.free == 0 && pool.take() == nil)
        }
        precondition(live.count == capacity)
        // Only the final release can recycle the original frame.
        pool.release(original)
        precondition(pool.take() == original && !pool.shared(original))
        for frame in live { pool.release(frame) }
        precondition(pool.free == capacity)

        // A child exiting without a write drops a reservation, not a frame.
        let page = pool.take()!
        pool.retain(page)
        pool.release(page)
        precondition(!pool.shared(page) && pool.free == capacity - 1)
        pool.release(page)
        precondition(pool.free == capacity)
    }
}
