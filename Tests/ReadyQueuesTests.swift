@main
struct ReadyQueuesTests {
    static func main() {
        var queues = ReadyQueues()
        queues.reset(busy: 0)
        precondition(queues.candidate(on: 0) == nil)
        queues.enqueue(process: 0, thread: 0, mask: 1, last: 3, rank: 255, order: 1)
        precondition(queues.candidate(on: 3) == nil)
        queues.enqueue(process: 0, thread: 1, mask: 6, last: 2, rank: 255, order: 2)
        precondition(queues.targets == 5)
        precondition(queues.candidate(on: 1)?.thread == 1) // steal
        queues.enqueue(process: 2, thread: 2, mask: 6, last: 2, rank: 255, order: 3)
        precondition(queues.targets == 7)
        precondition(queues.candidate(on: 1)?.thread == 2)
        precondition(queues.candidate(on: 2)?.thread == 1)
        queues.enqueue(process: 3, thread: 3, mask: 15, last: 3, rank: 8, order: 4)
        for cpu in 0..<4 { precondition(queues.candidate(on: cpu)?.process == 3) }
        // Realtime FIFO beats locality even if the older thread is remote.
        queues.enqueue(process: 1, thread: 4, mask: 15, last: 0, rank: 8, order: 2)
        for cpu in 0..<4 { precondition(queues.candidate(on: cpu)?.thread == 4) }
        queues.reset(busy: 3)
        queues.enqueue(process: 0, thread: 0, mask: 15, last: 0, rank: 255, order: 5)
        precondition(queues.targets == 4)
        queues.enqueue(process: 0, thread: 1, mask: 4, last: 2, rank: 255, order: 4)
        precondition(queues.candidate(on: 2)?.thread == 1)
        precondition(queues.candidate(on: 3)?.thread == 0)
        print("Ready queue affinity, priority, FIFO, locality and stealing passed")
    }
}
