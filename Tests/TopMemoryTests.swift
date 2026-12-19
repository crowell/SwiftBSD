@main
struct TopMemoryTests {
    static func check(_ frames: borrowing FrameAllocator, active: UInt32, wired: UInt32) {
        unsafe TopMemory.snapshot = frames.usage
        precondition(TopMemory.total == FrameAllocator.capacity)
        precondition(TopMemory.active == active && TopMemory.wired == wired)
        precondition(TopMemory.inactive == 0 && TopMemory.laundry == 0)
        precondition(TopMemory.free + active + wired == TopMemory.total)
    }

    static func main() {
        var frames = FrameAllocator()
        check(frames, active: 0, wired: 0)
        let page = frames.take()!
        frames.reserveZero()
        frames.retain(page)
        precondition(frames.free == FrameAllocator.capacity - 3)
        check(frames, active: 1, wired: 0)

        // Two references wire one physical page. Dropping a lock and
        // splitting one owner leave the other owner's pin in effect.
        frames.pin(page)
        frames.pin(page)
        check(frames, active: 0, wired: 1)
        frames.release(page, pinned: true)
        let split = frames.take()!
        check(frames, active: 1, wired: 1)
        frames.unpin(page)
        frames.releaseZero()
        check(frames, active: 2, wired: 0)

        frames.retainReadOnly(page)
        frames.pin(page)
        frames.release(page)
        check(frames, active: 1, wired: 1)
        frames.release(page, pinned: true)
        frames.release(split)
        check(frames, active: 0, wired: 0)

        let metadata = frames.take(pinned: true)!
        let run = frames.reserveBuffer(count: 64, in: 0..<FrameAllocator.capacity)!
        check(frames, active: 0, wired: 65)
        frames.releaseRun(first: run, count: 64)
        frames.release(metadata, pinned: true)
        check(frames, active: 0, wired: 0)

        // Swapping a page in and discarding another free both slots,
        // while the transfer counters retain the different directions.
        SwapDevice.enable(true)
        let first = SwapDevice.take(8), second = SwapDevice.take(16)
        precondition(TopMemory.swapPagesOut == 2 && TopMemory.swapPagesIn == 0)
        SwapDevice.release(first, leaf: 8, pagedIn: true)
        SwapDevice.release(second, leaf: 16)
        SwapDevice.enable(false)
        precondition(SwapDevice.used == 0)
        precondition(TopMemory.swapPagesOut == 2 && TopMemory.swapPagesIn == 1)
        print("VM page residency, physical wiring and swap transfer counters passed")
    }
}
