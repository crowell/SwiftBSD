// Single CPU, round-robin scheduling. A task runs in its own address space
// until a timer interrupt, blocking call, exit, yield or syscall budget.
// Keep the suspended frame in supervisor RAM. Retrying a blocked call never
// re-enters user mode or depends on the instruction that issued the trap.
struct Scheduler {
    private enum State {
        case ready, io, waiting, suspended, timer(UInt64), zombie(UInt16)
        #if XFCE
        case umtx(UInt64)
        #endif
    }

    #if XFCE
    // Only the current register set is installed in Task. Other threads
    // use the same address space, descriptor table and signal actions.
    private struct Thread {
        let pid: UInt64
        let tid: UInt64
        var frame: UserFrame
        var state: State = .ready
        var retry = false
        var timeout: UInt64?
        var mask: SignalState.Mask
        var saved: SignalState.Mask?
    }

    private var threads = InlineArray<64, Thread?>(repeating: nil)
    private var nextID: UInt64 = 100100
    #endif

    private struct Task {
        var process: Process
        var frame: UserFrame
        var state = State.ready
        var retry = false
        #if XFCE
        var threadID: UInt64?
        var tid: UInt64 { threadID ?? (100000 + process.pid) }
        var cursor = 0
        var thread: Thread {
            get {
                Thread(pid: process.pid, tid: tid, frame: frame, state: state, retry: retry,
                       timeout: timeout, mask: process.signals.block, saved: process.signals.saved)
            }
            set {
                threadID = newValue.tid
                frame = newValue.frame
                state = newValue.state
                retry = newValue.retry
                timeout = newValue.timeout
                process.signals.block = newValue.mask
                process.signals.saved = newValue.saved
            }
        }
        #endif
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
        #if XFCE
        for i in 0..<threads.count {
            if case .io = threads[i]?.state { threads[i]?.state = .ready }
        }
        #endif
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
        #if XFCE
        discardThreads(task.process.pid)
        for i in 0..<threads.count {
            if case .waiting = threads[i]?.state { threads[i]?.state = .ready }
        }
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
            #if XFCE
            case 431:
                if r.x0 != 0 {
                    _ = UserSpace.write(r.x0, 8) { $0.storeWord(1, at: 0) }
                    wake(task.process.pid, r.x0, .max)
                }
                for i in 0..<threads.count where threads[i]?.pid == task.process.pid {
                    task.thread = threads[i]!
                    threads[i] = nil
                    return
                }
                finish(&task, 0)
                return
            case 432:
                let tid = task.tid
                result = UserSpace.write(r.x0, 8) { $0.storeWord(tid, at: 0) } ? .value(0) : .error(14)
            case 455:
                result = startThread(task)
            case 454:
                guard let status = umtx(&task) else { return }
                result = status
            #endif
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
                    #if XFCE
                    discardThreads(task.process.pid)
                    task.threadID = nil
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
            #if XFCE
            for j in 0..<threads.count where threads[j] != nil {
                Self.expire(&threads[j]!, now, &earliest, &pendingIO)
            }
            #endif
            for distance in 1...slots.count {
                let i = (previous + distance) % slots.count
                #if XFCE
                guard slots[i] != nil, slots[i]?.stopped == false else { continue }
                if case .zombie = slots[i]?.state { continue }
                var current = slots[i]!.thread
                Self.expire(&current, now, &earliest, &pendingIO)
                let cursor = slots[i]!.cursor
                for offset in 0..<threads.count {
                    let j = (cursor + offset) % threads.count
                    if threads[j]?.pid == current.pid, case .ready = threads[j]?.state {
                        let ready = threads[j]!
                        threads[j] = current
                        current = ready
                        slots[i]!.cursor = (j + 1) % threads.count
                        break
                    }
                }
                slots[i]!.thread = current
                if case .ready = current.state { return i }
                #else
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
                #endif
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

#if XFCE
extension Scheduler {
    private mutating func discardThreads(_ pid: UInt64) {
        for i in 0..<threads.count where threads[i]?.pid == pid { threads[i] = nil }
    }

    private static func expire(_ thread: inout Thread, _ now: UInt64, _ earliest: inout UInt64?,
                               _ pendingIO: inout Bool) {
        let deadline: UInt64
        switch thread.state {
        case .io:
            pendingIO = true
            if TerminalDevice.ready() != 0 { thread.state = .ready; return }
            guard let end = thread.timeout else { return }
            deadline = end
        case .timer(let end): deadline = end
        case .umtx:
            guard let end = thread.timeout else { return }
            deadline = end
        default: return
        }
        guard deadline <= now else {
            earliest = min(earliest ?? deadline, deadline)
            return
        }
        switch thread.state {
        case .timer: ResultCode.value(0).apply(to: &thread.frame)
        case .umtx:
            ResultCode.error(60).apply(to: &thread.frame)
            thread.retry = false
            thread.timeout = nil
        default: break
        }
        thread.state = .ready
    }

    private mutating func startThread(_ task: Task) -> ResultCode {
        let r = task.frame
        guard r.x1 == 104 else { return .error(22) }
        guard let (pc, arg, base, size, tls, child, parent, flags) = UserSpace.read(r.x0, r.x1, {
            ($0.littleWord(at: 0), $0.littleWord(at: 8), $0.littleWord(at: 16),
             $0.littleWord(at: 24), $0.littleWord(at: 32), $0.littleWord(at: 48),
             $0.littleWord(at: 56), $0.littleWord(at: 64) & 0xffff_ffff)
        }) else { return .error(14) }
        guard flags & ~6 == 0, base < AnonymousMemory.upperBound, size >= 16,
              size <= AnonymousMemory.upperBound - base, tls < AnonymousMemory.upperBound, pc < AnonymousMemory.upperBound,
              pc & 3 == 0, nextID < 0x8000_0000 else { return .error(22) }
        for i in 0..<threads.count where threads[i] == nil {
            let id = nextID
            guard child == 0 || UserSpace.write(child, 8, { $0.storeWord(id, at: 0) }),
                  parent == 0 || UserSpace.write(parent, 8, { $0.storeWord(id, at: 0) })
            else { return .error(14) }
            nextID += 1
            var frame = Process.entry(pc: pc, stack: (base + size) & ~15)
            frame.x0 = arg
            frame.tls = tls
            threads[i] = Thread(pid: task.process.pid, tid: id, frame: frame, mask: task.process.signals.block)
            return .value(0)
        }
        return .error(35)
    }

    private mutating func wake(_ pid: UInt64, _ address: UInt64, _ count: UInt64) {
        var left = count
        for i in 0..<threads.count where left != 0 && threads[i]?.pid == pid {
            if case .umtx(address) = threads[i]?.state {
                if !threads[i]!.retry { ResultCode.value(0).apply(to: &threads[i]!.frame) }
                threads[i]?.timeout = nil
                threads[i]?.state = .ready
                left -= 1
            }
        }
    }

    // All comparisons and transitions to sleep happen in EL1 on the
    // single vCPU. No user-mode store can race the comparison.
    private mutating func umtx(_ task: inout Task) -> ResultCode? {
        let r = task.frame
        let pid = task.process.pid
        let op = r.x1 & 0xffff_ffff
        let address = r.x0
        switch op {
        case 3, 16, 18, 22:
            wake(pid, address, op == 18 || op == 22 ? 1 : r.x2)
            return .value(0)
        case 21:
            guard r.x2 <= 1024 else { return .error(22) }
            for i in 0..<r.x2 {
                guard let pointer = UserSpace.read(address &+ i * 8, 8, { $0.littleWord(at: 0) })
                else { return .error(14) }
                wake(pid, pointer, .max)
            }
            return .value(0)
        case 2:
            guard let value = UserSpace.read(address, 8, { $0.littleWord(at: 0) })
            else { return .error(14) }
            if value != r.x2 { return .value(0) }
        case 12, 13, 14:
            // FreeBSD urwlock slow path. Force the last unlock through
            // the kernel if readers or writers are sleeping on this word.
            guard let state = UserSpace.read(address, 8, { $0.littleWord(at: 0) & 0xffff_ffff })
            else { return .error(14) }
            let readers = state & 0x1fff_ffff
            let writer = state & 0x8000_0000
            let value: UInt64
            let blocked: Bool
            if op == 14 {
                if writer == 0 && readers == 0 { return .error(1) }
                value = writer == 0 ? readers - 1 : 0
                blocked = false
            } else if op == 13 {
                blocked = writer | readers != 0
                value = blocked ? state | 0x4000_0000 : 0x8000_0000
            } else {
                guard readers < 0x1fff_ffff else { return .error(35) }
                blocked = writer != 0
                value = blocked ? state | 0x2000_0000 : state + 1
            }
            guard UserSpace.write(address, 4, { bytes in
                for i in 0..<4 { bytes[i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
            }) else { return .error(14) }
            if op == 14 { wake(pid, address, .max) }
            if !blocked { return .value(0) }
        case 4, 5, 6, 11, 15, 17:
            guard let value = UserSpace.read(address, 4, { bytes in
                var word: UInt64 = 0
                for i in 0..<4 { word |= UInt64(bytes[i]) << (i * 8) }
                return word
            }) else { return .error(14) }
            if op == 11 || op == 15 {
                if value != r.x2 & 0xffff_ffff { return .value(0) }
            } else {
                let owner = value & 0x7fff_ffff
                let contested: UInt64 = 0x8000_0000
                if op == 6 && owner != task.tid { return .error(1) }
                if op == 4 && owner != 0 { return .error(16) }
                if op == 17 && owner == 0 { return .value(0) }
                let next = op == 6 ? 0 : owner == 0 ? task.tid | (value & contested) : value | contested
                guard UserSpace.write(address, 4, { bytes in
                    for i in 0..<4 { bytes[i] = UInt8(truncatingIfNeeded: next >> (i * 8)) }
                }) else { return .error(14) }
                if op == 6 { wake(pid, address, .max); return .value(0) }
                if owner == 0 { return .value(0) }
            }
        default: return .error(45)
        }
        if r.x4 != 0 {
            var request = UserFrame()
            request.x8 = 244
            request.x2 = r.x4
            if r.x3 >= 24 {
                guard let spec = UserSpace.read(r.x4, 24, { $0.littleWord(at: 16) })
                else { return .error(14) }
                request.x0 = spec >> 32
                request.x1 = spec & 1
            }
            var deadline: UInt64?
            let error = SystemInfo.sleepError(request) { deadline = $0; return 1 }
            guard error == 0 else { return .error(error) }
            guard let deadline else { return .error(60) }
            task.timeout = deadline
        }
        task.retry = op == 5 || op == 12 || op == 13
        task.state = .umtx(address)
        return nil
    }
}
#endif
