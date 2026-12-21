// The timer makes sleeping threads eligible; PendSV calls this selector once
// per dispatch. Waiting jobs rotate even when the current job never yields.
typealias ThreadWaitSlots<Element> = InlineArray<8, Element>

@_cdecl("swift_pick")
func pick(_ ready: UInt32, _ cursor: UInt32) -> UInt32 {
    var queues = ReadyQueues()
    queues.reset(busy: 0)
    var order: UInt64 = 0
    for offset in 1...8 {
        order &+= 1
        let slot = (Int(cursor) + offset) & 7
        if ready & (1 << slot) == 0 { continue }
        let rank: UInt8 = slot == 2 ? 0 : slot == 1 ? 1 : 2
        queues.enqueue(process: 0, thread: slot, mask: 1, last: 0, rank: rank, order: order)
    }
    return UInt32(queues.candidate(on: 0)?.thread ?? 0)
}

@_cdecl("swift_worker")
func worker(_ kind: UInt32, _ interval: UInt32) {
    if kind == UInt32(TASK_SLEEP) {
        task_sleep(interval)
        return
    }
    var lit = false
    while true {
        if kind == UInt32(TASK_BLINK) {
            lit.toggle()
            board_aux_led(lit ? 1 : 0)
        }
        task_work()
        if kind != UInt32(TASK_SPIN) { task_sleep(interval) }
    }
}

private func number(_ text: Span<UInt8>) -> UInt32? {
    if text.isEmpty { return nil }
    var value: UInt32 = 0
    for i in 0..<text.count {
        let digit = text[i] &- 48
        if digit > 9 || value > (UInt32.max - UInt32(digit)) / 10 { return nil }
        value = value * 10 + UInt32(digit)
    }
    return value
}

private func taskName(_ kind: UInt32) -> StaticString {
    switch Int(kind) {
    case TASK_IDLE: return "idle"
    case TASK_SHELL: return "shell"
    case TASK_HEARTBEAT: return "heartbeat"
    case TASK_SPIN: return "spin"
    case TASK_COUNT: return "count"
    case TASK_SLEEP: return "sleep"
    case TASK_USER: return "user"
    case TASK_BSD: return "rescue"
    default: return "blink"
    }
}

func jobs(_ command: Span<UInt8>, _ args: Span<UInt8>) -> Bool {
    let onlyJobs = matches(command, "jobs")
    if onlyJobs || matches(command, "ps") {
        guard args.isEmpty else { Console.write("unexpected arguments\n"); return true }
        Console.write("PID NAME STATE RUNS WORK\n")
        for slot in (onlyJobs ? 3 : 0)..<TASK_SLOTS {
            let t = task_info(UInt32(slot))
            if t.kind == 0 { continue }
            decimal(t.pid); uart_write(32)
            Console.write(taskName(t.kind))
            Console.write(t.sleeping != 0 ? " sleep " : slot == 1 ? " running " : " ready ")
            decimal(t.runs); uart_write(32); decimal(t.work); uart_write(10)
        }
        return true
    }
    if matches(command, "kill") {
        guard let pid = number(args) else { Console.write("usage: kill PID\n"); return true }
        if pid < 3 { Console.write("protected task\n") }
        else { Console.write(task_kill(pid) != 0 ? "killed\n" : "no such job\n") }
        return true
    }
    let kind: Int
    if matches(command, "spin") { kind = TASK_SPIN }
    else if matches(command, "sleep") { kind = TASK_SLEEP }
    else if matches(command, "count") { kind = TASK_COUNT }
    else if matches(command, "blink") { kind = TASK_BLINK }
    else { return false }
    let background = !args.isEmpty && args[args.count - 1] == 38
    var end = args.count - (background ? 1 : 0)
    while end > 0 && args[end - 1] == 32 { end -= 1 }
    let period = number(args.extracting(0..<end)) ?? 0
    if !(kind == TASK_SPIN ? end == 0 : period > 0 && period <= 86_400_000) ||
        (!background && kind != UInt32(TASK_SLEEP)) {
        Console.write("usage: spin & | count MS & | blink MS & | sleep MS [&]\n")
        return true
    }
    if !background {
        shell_delay(period)
        return true
    }
    if kind == TASK_BLINK {
        for slot in 3..<TASK_SLOTS where task_info(UInt32(slot)).kind == UInt32(TASK_BLINK) {
            Console.write("blue LED busy\n")
            return true
        }
    }
    let pid = task_spawn(UInt32(kind), period)
    if pid == 0 { Console.write("job table full\n") }
    else { uart_write(91); decimal(pid); Console.write("] "); Console.write(taskName(UInt32(kind))); uart_write(10) }
    return true
}
