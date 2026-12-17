// Single CPU, round-robin scheduling. A task runs in its own address space
// until a timer interrupt, blocking call, exit, yield or syscall budget.
// Keep the suspended frame in supervisor RAM. Retrying a blocked call never
// re-enters user mode or depends on the instruction that issued the trap.
struct Scheduler {
    private enum State {
        case ready, io, waiting, suspended, timer(UInt64), zombie(UInt16)
    }

    private struct Task {
        var process: Process
        var frame: UserFrame
        var state = State.ready
        var retry = false
        var execed = false
        var stopped = false
        #if GRAPHICS && STORAGE && MULTIUSER
        var desktopSession = false
        #endif
        var jobEvent: UInt16?

        mutating func stop(_ signal: UInt16) {
            stopped = true
            jobEvent = (signal << 8) | 0x7f
        }
        var timeout: UInt64?

        func record(running: Bool) -> ProcessInfo.Record {
            let status: ProcessInfo.State
            switch state {
            case .ready: status = running ? .running : .runnable
            case .zombie(let code): status = .zombie(code)
            default: status = .sleeping
            }
            let ids = process.credentials
            return ids.groups.withSupplementary { groups in
                process.info.record(pid: process.pid, ppid: process.ppid, uid: process.uid,
                                    group: process.group, session: process.session,
                                    tty: process.fs.controllingTTY, state: stopped ? .stopped : status,
                                    nice: process.resources.nice, loginClass: process.resources.loginClass.span,
                                    realUID: ids.realUID, savedUID: ids.savedUID, gid: ids.groups.effective,
                                    realGID: ids.realGID, savedGID: ids.savedGID, groups: groups)
            }
        }
    }

    private var slots = InlineArray<17, Task?>(repeating: nil)
    private var root = 0

    private func processInfo(_ r: UserFrame, current: Task) -> ResultCode? {
        ProcessInfo.call(r) { rows in
            for i in 0..<slots.count { rows[i] = slots[i]?.record(running: false) }
            rows[Int(current.process.pid) - 1] = current.record(running: true)
        }
    }

    private mutating func fork(_ parent: Task) -> ResultCode {
        var count: UInt64 = 1
        for i in 0..<slots.count where slots[i]?.process.uid == parent.process.uid { count += 1 }
        guard count < parent.process.resources.processLimit else { return .error(35) }
        let pid = parent.process.pid
        for i in (root + 1)..<slots.count where slots[i] == nil && i + 1 != pid {
            guard UserSpace.clone(into: i) else { return .error(12) }
            var child = Task(process: parent.process, frame: parent.frame)
            child.process.ppid = pid
            child.process.pid = UInt64(i + 1)
            child.process.fs.onFork()
            child.process.signals.onFork()
            ResultCode.value(0).apply(to: &child.frame)
            #if arch(x86_64)
            child.frame.x2 = 1
            #else
            child.frame.x1 = 1
            #endif
            slots[i] = child
            return .value(child.process.pid)
        }
        return .error(35)
    }

    private mutating func wait(_ task: Task) -> ResultCode? {
        let r = task.frame
        let requested = Int64(Int32(truncatingIfNeeded: r.x0))
        guard r.x2 & 0xffff_fff8 == 0 else { return .error(22) }
        var live = false
        for i in 0..<slots.count {
            guard let child = slots[i], child.process.ppid == task.process.pid else { continue }
            let group = child.process.group
            guard requested == -1 || requested == child.process.pid ||
                  (requested == 0 && group == task.process.group) ||
                  (requested < -1 && -requested == group) else { continue }
            live = true
            let status: UInt16
            let reap: Bool
            if case .zombie(let code) = child.state {
                status = code
                reap = true
            } else if let event = child.jobEvent, r.x2 & (child.stopped ? 2 : 4) != 0 {
                status = event
                reap = false
            } else {
                continue
            }
            if r.x1 != 0 && !UserSpace.write(r.x1, 4, { bytes in
                bytes.update(repeating: 0)
                bytes[0] = UInt8(truncatingIfNeeded: status)
                bytes[1] = UInt8(status >> 8)
            }) { return .error(14) }
            if r.x3 != 0 && !UserSpace.write(r.x3, 144, { $0.update(repeating: 0) }) {
                return .error(14)
            }
            if reap { slots[i] = nil }
            else { slots[i]?.jobEvent = nil }
            return .value(child.process.pid)
        }
        if !live { return .error(10) }
        return r.x2 & 1 != 0 ? .value(0) : nil
    }

    private mutating func groupCall(_ r: UserFrame, _ process: inout Process) -> ResultCode {
        let pid = r.x0 == 0 ? process.pid : r.x0 & 0xffff_ffff
        guard pid > 0, pid <= slots.count else { return .error(3) }
        let index = Int(pid) - 1
        guard let target = pid == process.pid ? process : slots[index]?.process else { return .error(3) }
        if r.x8 == 207 || r.x8 == 310 { return .value(r.x8 == 207 ? target.group : target.session) }
        if pid != process.pid {
            guard target.ppid == process.pid else { return .error(3) }
            if slots[index]?.execed == true { return .error(13) }
        }
        let group = r.x1 == 0 ? pid : r.x1 & 0xffff_ffff
        guard group <= Int32.max else { return .error(22) }
        guard target.session == process.session, pid != target.session else { return .error(1) }
        if group != pid && group != process.group {
            var found = false
            for i in 0..<slots.count where slots[i]?.process.group == group {
                if slots[i]?.process.session == process.session { found = true; break }
            }
            if !found { return .error(1) }
        }
        if pid == process.pid { process.group = group }
        else { slots[index]?.process.group = group }
        return .value(0)
    }

    private mutating func wakeIO() {
        for i in 0..<slots.count {
            if case .io = slots[i]?.state { slots[i]?.state = .ready }
        }
    }

    // A blocked task owns a complete trap frame. Interrupt the call before
    // the signal frame is staged on the task's own user stack.
    private mutating func post(_ signal: UInt64, to index: Int) {
        guard var target = slots[index] else { return }
        if case .zombie = target.state { return }
        target.process.signals.post(signal)
        if target.process.signals.ready {
            switch target.state {
            case .ready where target.retry:
                // A wakeup can race a signal before the blocked syscall
                // has been retried. It still needs the EINTR return frame.
                fallthrough
            case .io, .waiting, .timer, .suspended:
                let result: ResultCode = target.frame.x8 == 244 ? .value(4) : .error(4)
                result.apply(to: &target.frame)
                target.state = .ready
                target.retry = false
                target.timeout = nil
            default: break
            }
        }
        slots[index] = target
    }

    private mutating func notifyJobParent(_ pid: UInt64) {
        guard pid > 0 else { return }
        let i = Int(pid) - 1
        if slots[i]?.process.signals.wantsJobEvents == true { post(20, to: i) }
        if case .waiting = slots[i]?.state { slots[i]?.state = .ready }
    }

    private mutating func kill(_ r: UserFrame, _ process: inout Process) -> ResultCode {
        let id = Int64(Int32(truncatingIfNeeded: r.x0))
        let signal = r.x1 & 0xffff_ffff
        guard signal <= 128 else { return .error(22) }
        if r.x8 == 433 && id != -1 && id != process.pid { return .error(3) }
        func matches(_ target: Process) -> Bool {
            if r.x8 == 433 { return target.pid == process.pid }
            switch id {
            case 0: return target.group == process.group
            case -1: return target.pid > 1 && target.pid != process.pid
            case ..<(-1): return target.group == -id
            default: return target.pid == id
            }
        }
        var matched = false, denied = false
        if matches(process) {
            process.signals.post(signal)
            matched = true
        }
        for i in 0..<slots.count {
            guard let target = slots[i]?.process, matches(target) else { continue }
            if process.uid != 0 && target.uid != process.uid { denied = true; continue }
            matched = true
            if case .zombie = slots[i]?.state { continue }
            var changed = false
            if slots[i]?.process.signals.takeStop(signal) == true {
                if slots[i]?.stopped == false {
                    slots[i]?.stop(UInt16(signal))
                    changed = true
                }
            } else {
                if slots[i]?.stopped == true && (signal == 19 || signal == 9) {
                    slots[i]?.stopped = false
                    changed = signal == 19
                    slots[i]?.jobEvent = changed ? 19 : nil
                }
                post(signal, to: i)
            }
            if changed {
                if target.ppid == process.pid {
                    if process.signals.wantsJobEvents { process.signals.post(20) }
                } else { notifyJobParent(target.ppid) }
            }
        }
        return matched ? .value(0) : .error(denied ? 1 : 3)
    }

    private mutating func finish(_ task: inout Task, _ status: UInt16) {
        #if GRAPHICS && STORAGE && MULTIUSER
        if task.desktopSession { Display.rootSession(false) }
        #endif
        task.process.fs.onExit()
        let pid = task.process.pid
        UserSpace.destroy(Int(pid) - 1)
        task.state = .zombie(status)
        if task.process.ppid != 0 { post(20, to: Int(task.process.ppid) - 1) }
        for i in 0..<slots.count {
            if slots[i]?.process.ppid == pid { slots[i]?.process.ppid = UInt64(root + 1) }
            if case .waiting = slots[i]?.state { slots[i]?.state = .ready }
        }
        wakeIO()
    }

    private mutating func runSlice(_ task: inout Task) {
        for step in 0..<task.process.resources.sliceBudget {
            #if NETWORK
            if step & 7 == 0 && Network.service() { wakeIO() }
            #else
            _ = step
            #endif
            if !task.retry, let signal = task.process.signals.deliver(&task.frame) {
                if SignalState.stops(UInt64(signal)) {
                    task.stop(signal)
                    notifyJobParent(task.process.ppid)
                } else {
                    finish(&task, signal)
                }
                return
            }
            if !task.retry {
                switch Process.trap(&task.frame, isChild: task.process.pid != root + 1) {
                case .syscall: break
                case .preempt: return
                case .retry:
                    // A resolved page fault consumes one step of this slice.
                    // Retry the store without rotating the entire run queue.
                    continue
                case .signal(let signal):
                    finish(&task, signal)
                    return
                }
            }
            let retrying = task.retry
            task.retry = false
            let r = task.frame
            let result: ResultCode
            switch r.x8 {
            case 1:
                finish(&task, UInt16(r.x0 & 255) << 8)
                return
            case 2, 66:
                result = fork(task)
            case 7:
                guard let status = wait(task) else {
                    task.state = .waiting
                    task.retry = true
                    return
                }
                result = status
            case 37, 433:
                result = kill(r, &task.process)
            case 341: // sigsuspend
                if let error = task.process.signals.suspend(r.x0) { result = error }
                else if task.process.signals.ready { result = .error(4) }
                else {
                    task.state = .suspended
                    return
                }
            case 417:
                if let failure = task.process.signals.restore(&task.frame) { failure.apply(to: &task.frame) }
                continue
            case 59:
                if let failure = task.process.exec(&task.frame) { failure.apply(to: &task.frame) }
                else {
                    #if GRAPHICS && STORAGE && MULTIUSER
                    let parent = task.process.ppid
                    let login = parent > 0 && parent <= slots.count &&
                        slots[Int(parent - 1)]?.process.info.named("login") == true
                    if task.process.uid == 0 && login && task.process.info.named("sh") &&
                       task.process.fs.controllingTTY != nil && !task.desktopSession {
                        task.desktopSession = true
                        Display.rootSession(true)
                    }
                    #endif
                    task.execed = true
                    wakeIO()
                }
                continue
            case 82, 207, 310:
                result = groupCall(r, &task.process)
            #if arch(x86_64)
            case 165:
                result = Process.sysarch(&task.frame)
            #endif
            case 202:
                result = processInfo(r, current: task) ?? task.process.dispatch(r)
            case 93, 209, 522, 545: // select, poll, pselect, ppoll
                let mask = r.x8 == 522 ? r.x5 : r.x8 == 545 ? r.x3 : 0
                if mask != 0 && !retrying {
                    if let error = task.process.signals.suspend(mask) {
                        error.apply(to: &task.frame)
                        continue
                    }
                    if task.process.signals.ready {
                        ResultCode.error(4).apply(to: &task.frame)
                        continue
                    }
                }
                guard let check = IOWait.scan(r, fs: &task.process.fs, deadline: &task.timeout,
                                              now: clock_ticks(), hz: SystemInfo.frequency) else {
                    task.state = .io
                    task.retry = true
                    return
                }
                if mask != 0 { task.process.signals.resumeMask() }
                if case .error(4) = check { task.process.signals.post(2) }
                task.timeout = nil
                result = check
            case 240, 244:
                var deadline: UInt64?
                let error = SystemInfo.sleepError(r) { deadline = $0; return 1 }
                if let deadline {
                    task.state = .timer(deadline)
                    return
                }
                result = error == 0 || r.x8 == 244 ? .value(error) : .error(error)
            case 331: // sched_yield
                ResultCode.value(0).apply(to: &task.frame)
                return
            default:
                result = task.process.dispatch(r)
                if case .error(32) = result {
                    let noSignal = (r.x8 == 133 && r.x3 & 0x20000 != 0) ||
                                   (r.x8 == 28 && r.x2 & 0x20000 != 0) // MSG_NOSIGNAL
                    #if NETWORK && LOCAL_SOCKETS
                    if !noSignal && !task.process.fs.suppressesSignal(r.x0) { task.process.signals.post(13) }
                    #else
                    if !noSignal { task.process.signals.post(13) }
                    #endif
                }
                if case .error(4) = result, r.x8 == 3 { task.process.signals.post(2) }
                if case .error(35) = result, task.process.fs.shouldBlock(r) {
                    task.state = .io
                    task.retry = true
                    return
                }
                switch r.x8 {
                case 3, 4, 6, 27...30, 90, 92, 98, 120, 121, 133, 134, 541, 575: wakeIO()
                default: break
                }
            }
            result.apply(to: &task.frame)
        }
    }

    private mutating func next(after previous: Int) -> Int {
        while true {
            #if NETWORK
            if Network.service() { wakeIO() }
            #endif
            #if GRAPHICS && FRAMEBUFFER
            if Framebuffer.poll() { wakeIO() }
            #elseif GRAPHICS
            Display.tick()
            #endif
            let now = clock_ticks()
            var earliest: UInt64?
            var pendingIO = false
            for distance in 1...slots.count {
                let i = (previous + distance) % slots.count
                guard let state = slots[i]?.state, slots[i]?.stopped == false else { continue }
                switch state {
                case .ready: return i
                case .io:
                    pendingIO = true
                    if let deadline = slots[i]?.timeout { earliest = min(earliest ?? deadline, deadline) }
                    if TerminalDevice.ready() != 0 || (slots[i]?.timeout ?? .max) <= now {
                        slots[i]?.state = .ready
                        return i
                    }
                case .timer(let deadline):
                    if now >= deadline {
                        ResultCode.value(0).apply(to: &slots[i]!.frame)
                        slots[i]?.state = .ready
                        return i
                    }
                    earliest = min(earliest ?? deadline, deadline)
                default: break
                }
            }
            // The UART is polled. Bound input latency while a timer is pending.
            if let deadline = earliest {
                // Also bound each cooperative TSC wait on machines without
                // a usable APIC. Recheck the original deadline on every wake.
                let slice = SystemInfo.frequency / (pendingIO ? 1000 : 2)
                let until = now + min(deadline - now, slice)
                if clock_wait(until) == 0 {
                    for i in 0..<slots.count {
                        if case .timer = slots[i]?.state {
                            let error: ResultCode = slots[i]?.frame.x8 == 244 ? .value(45) : .error(45)
                            error.apply(to: &slots[i]!.frame)
                            slots[i]?.state = .ready
                        }
                    }
                }
            }
        }
    }

    mutating func run(_ process: Process, pc: UInt64, stack: UInt64) -> UInt64 {
        root = Int(process.pid) - 1
        var active = root
        slots[active] = Task(process: process, frame: Process.entry(pc: pc, stack: stack))
        while true {
            UserSpace.activate(active)
            var task = slots[active]!
            slots[active] = nil
            runSlice(&task)
            #if GRAPHICS && STORAGE && MULTIUSER
            if task.desktopSession && task.process.uid != 0 {
                task.desktopSession = false
                Display.rootSession(false)
            }
            #endif
            if case .zombie(let status) = task.state, active == root {
                for i in 0..<slots.count where slots[i] != nil {
                    slots[i]?.process.fs.onExit()
                    UserSpace.destroy(i)
                }
                let signal = status & 0x7f
                return signal == 0 ? UInt64(status >> 8) : 128 + UInt64(signal)
            }
            slots[active] = task
            active = next(after: active)
        }
    }
}
