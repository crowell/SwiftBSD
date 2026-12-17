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
        for i in stride(from: 0, to: FrameAllocator.capacity, by: 3) {
            pool.release(i)
            allocated.remove(i)
        }
        precondition(allocated.count + pool.free == FrameAllocator.capacity)
        while let index = pool.take() { precondition(allocated.insert(index).inserted) }
        precondition(allocated.count == FrameAllocator.capacity)
        for index in allocated { pool.release(index) }
        precondition(pool.free == FrameAllocator.capacity)
        print("Physical frame allocation, exhaustion and reuse tests passed")
    }
}
