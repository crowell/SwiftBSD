@main
struct TopMemoryTests {
    static func totalBytes(_ count: Int) -> [UInt8] {
        var output = [UInt8](repeating: 0xff, count: count)
        var span = output.mutableSpan
        TopMemory.writeTotal(&span)
        return output
    }

    static func totals(_ frames: borrowing FrameAllocator) {
        unsafe TopMemory.snapshot = frames.usage
        var sample = TopMemory.Tasks()
        sample.virtualPages = (1 << 32) + 5
        sample.thread(ready: true, priority: 120)
        sample.thread(ready: true, priority: 35)
        sample.thread(ready: false, priority: 45)
        for _ in 0..<257 { sample.thread(ready: false, priority: 46) }
        unsafe TopMemory.tasks = sample
        let bytes = totalBytes(88)
        func word(_ offset: Int, width: Int = 8) -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<width { value |= UInt64(bytes[offset + i]) << (8 * i) }
            return value
        }
        precondition(word(0) == sample.virtualPages && word(8) == word(0))
        precondition(word(16) == 1 && word(24) == 1)
        for i in 4..<8 { precondition(word(i * 8) == 1) }
        precondition(word(64) == FrameAllocator.capacity - 1)
        precondition(word(72, width: 2) == 2 && word(74, width: 2) == 1)
        precondition(word(76, width: 2) == 0 && word(78, width: 2) == 257)
        precondition(word(80) == 0)
        for n in 0..<88 { precondition(totalBytes(n).elementsEqual(bytes.prefix(n))) }
    }

    static func check(_ frames: borrowing FrameAllocator, active: UInt32, wired: UInt32) {
        unsafe TopMemory.snapshot = frames.usage
        precondition(TopMemory.total == FrameAllocator.capacity)
        precondition(TopMemory.active == active && TopMemory.wired == wired)
        precondition(TopMemory.inactive == 0 && TopMemory.laundry == 0)
        precondition(TopMemory.free + active + wired == TopMemory.total)
    }

    static func main() {
        var events = TopMemory.Events()
        for (op, flags) in [(2, 0), (251, 0x14), (66, 0), (251, 1 << 31),
                            (251, 0x10), (518, 0), (600, 1 << 31)] {
            events.fork(syscall: UInt64(op), flags: UInt64(flags), data: 12288, stack: 8192)
        }
        precondition(events.forks == 2 && events.forkPages == 10)
        precondition(events.vforks == 2 && events.vforkPages == 10)
        precondition(events.rforks == 3 && events.rforkPages == 15)
        var frames = FrameAllocator()
        check(frames, active: 0, wired: 0)
        let page = frames.take()!
        frames.reserveZero()
        precondition(frames.usage.shared == 0)
        frames.retain(page)
        frames.retain(page)
        totals(frames)
        frames.release(page)
        precondition(frames.usage.shared == 1)
        precondition(frames.free == FrameAllocator.capacity - 3)
        check(frames, active: 1, wired: 0)

        // Two references wire one physical page. Dropping a lock and
        // splitting one owner leave the other owner's pin in effect.
        frames.pin(page)
        frames.pin(page)
        check(frames, active: 0, wired: 1)
        frames.release(page, pinned: true)
        precondition(frames.usage.shared == 0)
        let split = frames.take()!
        check(frames, active: 1, wired: 1)
        frames.unpin(page)
        frames.releaseZero()
        check(frames, active: 2, wired: 0)

        frames.retainReadOnly(page)
        frames.retainReadOnly(page)
        precondition(frames.usage.shared == 1)
        frames.release(page)
        precondition(frames.usage.shared == 1)
        frames.pin(page)
        frames.release(page)
        precondition(frames.usage.shared == 0)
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
