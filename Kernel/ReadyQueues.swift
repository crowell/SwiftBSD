// Ready threads remain in their stable cells. In exclusive dispatch we refresh the
// per-CPU lists from the wait states, preserving FIFO order across scans.
// A cell can appear in exactly one list. No frame is copied to steal work.
struct ReadyQueues {
    struct Item {
        var next = -1
        var process = -1
        var thread = -1
        var mask: UInt8 = 0
        var rank: UInt8 = 0
        var order: UInt64 = 0
    }

    private struct Lane {
        var head = -1
        var count = 0
    }
    private var nodes = ThreadWaitSlots<Item>(repeating: Item())
    private var lanes = InlineArray<4, Lane>(repeating: Lane())
    private(set) var targets: UInt8 = 0

    mutating func reset(busy: UInt8) {
        targets = 0
        for cpu in 0..<4 {
            lanes[cpu] = Lane(count: busy & (1 << cpu) == 0 ? 0 : 1)
        }
    }

    mutating func enqueue(process: Int, thread: Int, mask: UInt8, last: UInt8,
                          rank: UInt8, order: UInt64) {
        precondition(mask != 0 && mask < 16)
        var home = mask & (1 << last) != 0 ? Int(last) : mask.trailingZeroBitCount
        for cpu in 0..<4 where mask & (1 << cpu) != 0 {
            if lanes[cpu].count < lanes[home].count { home = cpu }
        }
        nodes[thread] = Item(next: lanes[home].head, process: process, thread: thread,
                             mask: mask, rank: rank, order: order)
        lanes[home].head = thread
        lanes[home].count += 1
        targets |= 1 << home
    }

    // Select once per refresh. Prefer local work among equal priorities,
    // then steal the oldest eligible item. Never bypass a higher priority.
    func candidate(on cpu: Int) -> Item? {
        var chosen: Item?
        var local = false
        for offset in 0..<4 {
            let lane = (cpu + offset) & 3
            var index = lanes[lane].head
            while index >= 0 {
                let node = nodes[index]
                index = node.next
                if node.mask & (1 << cpu) == 0 { continue }
                if let best = chosen {
                    if node.rank > best.rank { continue }
                    if node.rank == best.rank && ((node.rank == 255 && local && offset != 0) || node.order >= best.order) {
                        continue
                    }
                }
                chosen = node
                local = offset == 0
            }
        }
        return chosen
    }
}
