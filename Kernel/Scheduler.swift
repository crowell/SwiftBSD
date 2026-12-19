// Round-robin timesharing and a priority-ordered real-time queue.
// A task runs in its own address space
// until a timer interrupt, blocking call, exit, yield or syscall budget.
// Keep the suspended frame in supervisor RAM. Retrying a blocked call never
// re-enters user mode or depends on the instruction that issued the trap.
struct Scheduler {
    #if ABI_OBSERVE
    private var trace = CallTrace()
    #endif
    private enum State {
        case ready, io(ProcessInfo.IOWaitReason?), waiting, suspended, timer(UInt64), zombie(UInt16)
        case umtx, parked, semaphore(Int), signalWait, message
        case sysv(UInt64), mq(UInt64)

        var ioWait: ProcessInfo.IOWaitReason? {
            if case .io(let reason) = self { return reason }
            return nil
        }
    }

    // Thread-local state has a fixed slot for the lifetime of the thread.
    // The address space, descriptor table and dispositions belong to Task.
    private struct Thread {
        let pid: UInt64
        var tid: UInt64
        var frame: UserFrame
        var state: State = .ready
        var retry = false
        var timeout: UInt64?
        var mask: SignalState.Mask
        var fastBlock: UInt64?
        var alternate = SignalState.AlternateStack()
        var saved: SignalState.Mask?
        var processWait: Filesystem.ProcessHold?
        var pipeInterests = Pipes.Interests()
        var blockedIO: Int?
        var pipeWritten: UInt64 = 0
        var vectors: UserSpace.PipeVectors?
        var sending: SendFile?
        var waitingFIFO: Int?
        var pending = PendingSignals()
        var eventWait = Kqueue.Wait()
        var umtx = UserMutex()
        var wakePending = false
        var name: ProcessInfo.Command?
        var priority = ProcessResources.Priority()
        var realtimeOrder: UInt64 = 0
        var messageWait: SysVMessages.Wait?
        var waitingSignals: SignalState.Mask?
        var extended = ExtendedError()
        var interruptedSleep: UInt64 = 0
        var domainPolicy: UInt32 = 2 // first touch
        var threadUsage = ResourceUsage()
        var cpu = SMP.Context()

        func eligible(_ change: Filesystem.IOChange) -> Bool {
            guard case .io(let reason) = state else { return false }
            switch change {
            case .rescan: break
            case .regularFile:
                // The offset or size can affect a knote on a regular file.
                // A poll of that kqueue uses the same registration path.
                switch reason {
                case .select, .kevent: return pipeInterests.regularFile
                default: return false
                }
            case .pipe(let endpoint, let writing):
                switch reason {
                case .select, .kevent:
                    return pipeInterests.contains(endpoint, writing: writing)
                case .read, .write:
                    guard let held = blockedIO else { return true }
                    if let index = Filesystem.waitingPipeEndpoint(held),
                       index != endpoint || writing != (frame.x8 == 4 || frame.x8 == 121) { return false }
                default:
                    // sendfile may own a blocked output independently.
                    return sending != nil
                }
            }
            if let held = blockedIO {
                let amount = (vectors?.total ?? (frame.x8 == 4 ? frame.x2 : UInt64.max)) - pipeWritten
                return Filesystem.canRetryIO(held, writing: frame.x8 == 4 || frame.x8 == 121,
                                             remaining: amount)
            }
            return true
        }
    }

    // Only the dispatcher resolves handles. Jobs carry an immutable identity
    // and a frame during user mode. Only a directory writer mutates a Process.
    private struct ThreadHandle {
        private struct Cell {
            var generation: UInt64 = 0
            var payload: Thread?
        }
        nonisolated(unsafe) private static var cells = ThreadWaitSlots<Cell>(repeating: Cell())
        nonisolated(unsafe) private static var serial: UInt64 = 0
        let identity: SMP.Identity

        private init(_ identity: SMP.Identity) { self.identity = identity }

        static func allocate(_ thread: consuming Thread, owner: UInt64? = nil) -> Self {
            // One entry per process plus one per occupied peer slot. Callers
            // reserve a PID or peer first, including on a full desktop.
            for i in 0..<(unsafe cells.count) where unsafe cells[i].payload == nil {
                unsafe serial += 1
                let generation = unsafe serial
                unsafe cells[i].generation = generation
                unsafe cells[i].payload = thread
                return Self(.init(process: owner ?? generation, slot: i, generation: generation))
            }
            preconditionFailure()
        }

        static func isLive(_ identity: SMP.Identity) -> Bool { Self(identity).live }

        @inline(__always) var live: Bool {
            let i = identity.slot
            return unsafe Self.cells[i].generation == identity.generation && Self.cells[i].payload != nil
        }

        var record: Thread {
            @inline(__always) _read {
                precondition(live)
                yield unsafe Self.cells[identity.slot].payload!
            }
            @inline(__always) nonmutating _modify {
                precondition(live)
                yield unsafe &Self.cells[identity.slot].payload!
            }
        }

        // Stable cell numbers survive a switch between current and peer.
        // In exclusive dispatch a waiter registers in the same critical section as
        // its last condition check. A signal or deadline can make a cell
        // ready without going through the I/O queue, so recheck the state.
        private nonisolated(unsafe) static var sleepers = InlineArray<7, UInt64>(repeating: 0)
        private nonisolated(unsafe) static var occupied: UInt8 = 0

        static var hasWaiters: Bool { unsafe occupied != 0 }

        func registerIO() {
            let word = identity.slot >> 6
            unsafe Self.sleepers[word] |= 1 << (identity.slot & 63)
            unsafe Self.occupied |= 1 << word
        }

        private static func unregisterIO(_ index: Int) {
            let word = index >> 6
            unsafe sleepers[word] &= ~(1 << (index & 63))
            if unsafe sleepers[word] == 0 { unsafe occupied &= ~(1 << word) }
        }

        // Shared handlers cannot make a blocked task runnable. If an
        // installed wait observes this operation, use exclusive dispatch
        // for both the mutation and its matching wakeup.
        static func observesRegularFile() -> Bool {
            var pending = unsafe occupied
            while pending != 0 {
                let word = pending.trailingZeroBitCount
                pending &= pending - 1
                var bits = unsafe sleepers[word]
                while bits != 0 {
                    let slot = word * 64 + bits.trailingZeroBitCount
                    bits &= bits - 1
                    if unsafe cells[slot].payload?.eligible(.regularFile) == true { return true }
                }
            }
            return false
        }

        static func wakeIO(_ change: Filesystem.IOChange) -> UInt8 {
            var pending = unsafe occupied
            var targets: UInt8 = 0
            while pending != 0 {
                let word = pending.trailingZeroBitCount
                pending &= pending - 1
                var bits = unsafe sleepers[word]
                while bits != 0 {
                    let slot = word * 64 + bits.trailingZeroBitCount
                    bits &= bits - 1
                    guard case .io = unsafe cells[slot].payload?.state else {
                        unregisterIO(slot)
                        continue
                    }
                    if unsafe cells[slot].payload!.eligible(change) {
                        unsafe cells[slot].payload!.state = .ready
                        targets |= 1 << (unsafe cells[slot].payload!.cpu.trapCPU)
                        unregisterIO(slot)
                    }
                }
            }
            return targets
        }

        func discardVectors() {
            precondition(live)
            if var plan = unsafe Self.cells[identity.slot].payload!.vectors {
                plan.release()
                unsafe Self.cells[identity.slot].payload!.vectors = nil
            }
        }

        func release() {
            precondition(live)
            Self.unregisterIO(identity.slot)
            discardVectors()
            unsafe Self.cells[identity.slot].payload = nil
        }

        // exec preserves the caller's frame and accounting but starts a
        // new incarnation, even when the visible TID stays the same.
        func exec(_ tid: UInt64) -> Self {
            precondition(live)
            unsafe Self.serial += 1
            let generation = unsafe Self.serial
            unsafe Self.cells[identity.slot].payload!.tid = tid
            unsafe Self.cells[identity.slot].generation = generation
            return Self(.init(process: identity.process, slot: identity.slot, generation: generation))
        }
    }

    // The peer directory stores only handles. Selecting a different thread
    // changes which handle is parked without moving either saved frame.
    private struct Peers {
        private var handles = ProcessInfo.ThreadSlots<ThreadHandle?>(repeating: nil)
        var count: Int { handles.count }

        mutating func insert(_ thread: consuming Thread, at index: Int, owner: UInt64) {
            precondition(handles[index] == nil)
            handles[index] = .allocate(thread, owner: owner)
        }

        mutating func remove(_ index: Int) {
            handles[index]!.release()
            handles[index] = nil
        }

        mutating func select(_ index: Int, in task: inout Task) {
            let next = handles[index]!
            precondition(next.identity.process == task.current.identity.process &&
                         next.identity.slot != task.current.identity.slot)
            task.saveLocalState()
            handles[index] = task.current
            task.current = next
            task.restoreLocalState()
        }

        subscript(_ index: Int) -> ThreadHandle? { handles[index] }
    }

    private var threads = Peers()
    // One past the highest occupied slot. Keep a small desktop's timer,
    // I/O and wakeup scans independent of the configured peer capacity.
    private var peerBound = 0
    private var nextID: UInt64 = 100100

    private mutating func trimPeers() {
        while peerBound > 0 && threads[peerBound - 1] == nil { peerBound -= 1 }
    }

    private struct Task {
        var process: Process
        var userTrace = UserTrace()
        let started = clock_ticks()
        // During RFSPAWN only the child may run in the parent's VM.
        // The parent's slot stays live, even with pending fatal signals.
        var lendingVM = false
        var borrowedVM: Int?
        var attachments = SysVSharedMemory.Attachments(repeating: nil)
        var current: ThreadHandle
        static func initialTID(_ pid: UInt64) -> UInt64 { 100000 + pid }
        @inline(__always) var tid: UInt64 { current.record.tid }
        var cursor = 0
        #if RACCT
        var threadLimit: UInt64?
        #endif
        var peers = 0
        var hadThreads = false

        init(process: consuming Process, frame: UserFrame) {
            current = .allocate(Thread(pid: process.pid, tid: Self.initialTID(process.pid),
                                       frame: frame, mask: process.signals.block))
            self.process = process
            saveLocalState()
        }

        // End the slot borrow before calling into the rest of the kernel.
        // In particular umtx.call may wake another thread in this same pool.
        // Inline the projections so Embedded Swift doesn't pass a copy of
        // the entire Task for every field access (see make check-stack).
        var frame: UserFrame {
            @inline(__always) get { current.record.frame }
            @inline(__always) nonmutating set { current.record.frame = newValue }
        }
        var state: State {
            @inline(__always) get { current.record.state }
            @inline(__always) nonmutating set {
                current.record.state = newValue
                if case .io = newValue { current.registerIO() }
            }
        }
        var retry: Bool {
            @inline(__always) get { current.record.retry }
            @inline(__always) nonmutating set { current.record.retry = newValue }
        }
        var timeout: UInt64? {
            @inline(__always) get { current.record.timeout }
            @inline(__always) nonmutating set { current.record.timeout = newValue }
        }
        var threadName: ProcessInfo.Command? {
            @inline(__always) get { current.record.name }
            @inline(__always) nonmutating set { current.record.name = newValue }
        }
        var realtimeOrder: UInt64 {
            @inline(__always) get { current.record.realtimeOrder }
            @inline(__always) nonmutating set { current.record.realtimeOrder = newValue }
        }
        var processWait: Filesystem.ProcessHold? {
            @inline(__always) get { current.record.processWait }
            @inline(__always) nonmutating set { current.record.processWait = newValue }
        }
        var blockedIO: Int? {
            @inline(__always) get { current.record.blockedIO }
            @inline(__always) nonmutating set { current.record.blockedIO = newValue }
        }
        var pipeWritten: UInt64 {
            @inline(__always) get { current.record.pipeWritten }
            @inline(__always) nonmutating set { current.record.pipeWritten = newValue }
        }
        var sending: SendFile? {
            @inline(__always) get { current.record.sending }
            @inline(__always) nonmutating set { current.record.sending = newValue }
        }
        var eventWait: Kqueue.Wait {
            @inline(__always) get { current.record.eventWait }
            @inline(__always) nonmutating set { current.record.eventWait = newValue }
        }
        var umtx: UserMutex {
            @inline(__always) get { current.record.umtx }
            @inline(__always) nonmutating set { current.record.umtx = newValue }
        }
        var wakePending: Bool {
            @inline(__always) get { current.record.wakePending }
            @inline(__always) nonmutating set { current.record.wakePending = newValue }
        }
        var messageWait: SysVMessages.Wait? {
            @inline(__always) get { current.record.messageWait }
            @inline(__always) nonmutating set { current.record.messageWait = newValue }
        }
        var waitingSignals: SignalState.Mask? {
            @inline(__always) get { current.record.waitingSignals }
            @inline(__always) nonmutating set { current.record.waitingSignals = newValue }
        }
        var extended: ExtendedError {
            @inline(__always) get { current.record.extended }
            @inline(__always) nonmutating set { current.record.extended = newValue }
        }
        var interruptedSleep: UInt64 {
            @inline(__always) get { current.record.interruptedSleep }
            @inline(__always) nonmutating set { current.record.interruptedSleep = newValue }
        }
        var domainPolicy: UInt32 {
            @inline(__always) get { current.record.domainPolicy }
            @inline(__always) nonmutating set { current.record.domainPolicy = newValue }
        }
        var threadUsage: ResourceUsage {
            @inline(__always) get { current.record.threadUsage }
            @inline(__always) nonmutating set { current.record.threadUsage = newValue }
        }
        var cpu: SMP.Context {
            @inline(__always) get { current.record.cpu }
            @inline(__always) nonmutating set { current.record.cpu = newValue }
        }
        var execution: SMP.Execution {
            SMP.Execution(identity: current.identity, pid: process.pid, tid: tid,
                          vmSlot: borrowedVM ?? Int(process.pid - 1), translationRoot: 0)
        }

        // SignalState, Filesystem and ProcessResources still expose their
        // serial syscall interfaces. Project just the selected thread's
        // fields there. Flush these fields before parking or modifying a
        // thread as a unit. No register or continuation is swapped.
        func saveLocalState() {
            current.record.mask = process.signals.block
            current.record.fastBlock = process.signals.fastBlock
            current.record.alternate = process.signals.alternate
            current.record.saved = process.signals.saved
            current.record.pending = process.signals.pending
            current.record.waitingFIFO = process.fs.waitingFIFO
            current.record.priority = process.resources.scheduling
        }

        mutating func restoreLocalState() {
            process.signals.block = current.record.mask
            process.signals.fastBlock = current.record.fastBlock
            process.signals.alternate = current.record.alternate
            process.signals.saved = current.record.saved
            process.signals.pending = current.record.pending
            process.fs.waitingFIFO = current.record.waitingFIFO
            process.resources.scheduling = current.record.priority
        }

        mutating func withThread<Result>(_ body: (inout Thread) -> Result) -> Result {
            saveLocalState()
            defer { restoreLocalState() }
            return body(&current.record)
        }

        mutating func notifySelected() {
            saveLocalState()
            Scheduler.notify(&current.record, using: process.signals)
            restoreLocalState()
        }

        var processUsage = ResourceUsage()
        var children = ResourceUsage()
        var exitValue: UInt32 = 0

        mutating func caughtSignal() {
            processUsage.signals &+= 1
            threadUsage.signals &+= 1
        }

        var usage: ResourceUsage {
            var value = processUsage
            value.peak = process.memory.peak
            return value
        }

        func getUsage(_ r: UserFrame) -> ResultCode {
            let source: ResourceUsage
            switch Int32(truncatingIfNeeded: r.x0) {
            case 0: source = usage
            case -1: source = children
            case 1: source = threadUsage
            default: return .error(22)
            }
            return source.copyOut(r.x1) ? .value(0) : .error(14)
        }

        // FreeBSD 15.2 keeps distinct zombie references for PID-based
        // waits and process descriptors. Neither can release the other.
        var waitByPID = true
        var isReaper = false
        var reaper: UInt64 = 0
        var subtree: UInt64 = 0
        var hasDescriptor = false
        var execed = false
        var stopped = false
        #if GRAPHICS && STORAGE && MULTIUSER && !FRAMEBUFFER
        var desktopSession = false
        #endif
        var jobEvent: UInt16?
        // nil means untraced. A zero event mask still requests signal stops.
        var traceMask: UInt64?
        var debug = ChildTrace()
        var traced: Bool { traceMask != nil }
        var waitEventMask: UInt32 { stopped ? (traced ? 32 : 2) : 4 }
        var alarm = IntervalTimer()
        var virtualAlarm = IntervalTimer()
        var profileAlarm = IntervalTimer()
        var barrier = MemoryBarrier()
        var setID: UInt64 = 1
        // PROC_ASLR_CTL is inherited by fork. SwiftBSD has no ASLR yet, so
        // only NOFORCE and FORCE_DISABLE are valid overrides.
        var aslrForce: UInt64 = 3
        // PROC_PDEATHSIG is not inherited across fork. Our exec path never
        // elevates set-ID executables, so ordinary exec preserves it.
        var deathSignal: UInt64 = 0
        var enforceOnExec = false
        var protection = ProcessInfo.Protection.normal

        mutating func procctl(_ r: UserFrame) -> ResultCode {
            guard r.x0 & 0xffff_ffff == 0, r.x1 == 0 || r.x1 == process.pid else { return .error(22) }
            switch r.x2 & 0xffff_ffff {
            case 8: // PROC_TRACE_STATUS for this process
                return UserSpace.write(r.x3, 4) { $0.put(0, traced ? debug.owner : 0, width: 4) }
                    ? .value(0) : .error(14)
            case 11, 21: // PROC_PDEATHSIG_CTL and PROC_WXMAP_CTL
                guard let n = UserSpace.read(r.x3, 4, { b in
                    UInt64(b[0]) | UInt64(b[1]) << 8 | UInt64(b[2]) << 16 | UInt64(b[3]) << 24
                }) else { return .error(14) }
                if r.x2 & 0xffff_ffff == 21 {
                    // A process can request enforcement for its next exec.
                    // Never weaken the current mapper to permit writable code.
                    if n == 1 { return .error(45) }
                    guard n == 2 else { return .error(22) }
                    enforceOnExec = true
                    return .value(0)
                }
                guard n <= 128 else { return .error(22) }
                deathSignal = n
                return .value(0)
            case 12: // PROC_PDEATHSIG_STATUS
                return UserSpace.write(r.x3, 4) { $0.put(0, deathSignal, width: 4) } ? .value(0) : .error(14)
            case 22: // PROC_WXMAP_STATUS, W+X denied by the mapper for all processes
                let flags: UInt64 = enforceOnExec ? 0x8000_0002 : 0x8000_0000
                return UserSpace.write(r.x3, 4) { $0.put(0, flags, width: 4) } ? .value(0) : .error(14)
            default: return .error(45)
            }
        }

        mutating func complete(_ result: ResultCode, _ request: UserFrame) {
            if case .error(let code) = result, !extended.report(request, code: code) {
                process.signals.post(11) // SIGSEGV on failed exterr_copyout
            }
            result.apply(to: &frame)
        }

        mutating func stop(_ signal: UInt16) {
            stopped = true
            jobEvent = (signal << 8) | 0x7f
        }

        func detail(_ kind: ProcessInfo.Detail, _ r: UserFrame) -> ResultCode {
            switch kind {
            case .groups:
                // Unlike kinfo_proc, this returns every supplementary GID.
                // FreeBSD 15 prefixes them with the separate effective GID.
                let ids = process.credentials.groups
                return ids.withSupplementary { list in
                    ProcessInfo.Detail.reply(r, size: UInt64(4 * (list.count + 1))) { out in
                        for i in 0..<out.count {
                            let group = i < 4 ? ids.effective : UInt64(list[i / 4 - 1])
                            out[i] = UInt8(truncatingIfNeeded: group >> (8 * (i % 4)))
                        }
                    }
                }
            case .umask: return ProcessInfo.Detail.number(r, process.fs.creationMask, size: 2)
            case .nfds: return ProcessInfo.Detail.number(r, process.fs.openCount, size: 4)
            case .psStrings: return ProcessInfo.Detail.number(r, UserSpace.psStrings, size: 8)
            case .vector:
                // The only syscall vector loaded on either architecture.
                let name = "FreeBSD ELF64".utf8Span.span
                return ProcessInfo.Detail.reply(r, size: UInt64(name.count + 1)) { out in
                    for i in 0..<out.count { out[i] = i == name.count ? 0 : name[i] }
                }
            }
        }

        func record(running: Bool, includeThreads: Bool, at now: UInt64) -> ProcessInfo.Record {
            let status: ProcessInfo.State
            switch state {
            case .ready: status = running ? .running : .runnable
            case .zombie(let code): status = .zombie(code)
            default: status = .sleeping
            }
            let ids = process.credentials
            var row = ids.groups.withSupplementary { groups in
                process.info.record(pid: process.pid, ppid: process.ppid, uid: process.uid,
                                    group: process.group, session: process.session, loginName: process.loginName.span,
                                    tty: process.fs.controllingTTY, state: stopped ? .stopped : status,
                                    nice: process.resources.nice, loginClass: process.resources.loginClass.span,
                                    realUID: ids.realUID, savedUID: ids.savedUID, gid: ids.groups.effective,
                                    realGID: ids.realGID, savedGID: ids.savedGID, groups: groups,
                                    thread: .init(pid: process.pid, tid: tid, name: threadName,
                                                  priority: process.resources.scheduling.value,
                                                  priorityClass: process.resources.scheduling.kind.rawValue,
                                                  runnable: status == .runnable || status == .running,
                                                  ioWait: state.ioWait),
                                    threadCount: peers + 1, jid: process.jid, traced: traced)
            }
            // PROC and PID aggregate every thread. ALL and INC_THREAD
            // expose only the named thread's counters in each record.
            row.thread.usage = (includeThreads ? threadUsage : usage).snapshot
            let hz = SystemInfo.frequency
            row.thread.lastCPU = cpu.last
            row.thread.pctCPU = cpu.usage.percent(at: now, hz: hz)
            if status == .sleeping { row.thread.sleepSeconds = (now &- cpu.usage.last) / hz }
            row.residentSeconds = (now &- started) / hz
            row.hadThreads = hadThreads
            row.children = children.snapshot
            row.footprint = process.memory
            row.protection = protection
            if let start = SystemInfo.wall.at(started) {
                row.started = (start.seconds, start.nanos / 1000)
            }
            return row
        }
    }

    // The table outlives every slice, including on the desktop where it is
    // too large for the boot stack. The only pointer is borrowed from its
    // MutableSpan for the duration of run. Follow it only under a directory grant.
    nonisolated(unsafe) private static var processes = ProcessSlots<Task?>(repeating: nil)

    @safe
    private struct Directory {
        private var storage = unsafe UnsafeMutableBufferPointer<Task?>(start: nil, count: 0)
        private(set) var active: Int?
        var count: Int { unsafe storage.count }

        // Keep optional lookup separate from payload access. Returning a
        // Task? by value here makes Swift reserve megabytes of temporary
        // storage for even a handful of field accesses in the dispatcher.
        @safe
        struct Entry {
            fileprivate let address: UnsafeMutablePointer<Task?>
            fileprivate let generation: UInt64

            var task: Task {
                @inline(__always) _read {
                    precondition(unsafe address.pointee!.current.identity.process == generation)
                    yield unsafe address.pointee!
                }
                @inline(__always) nonmutating _modify {
                    precondition(unsafe address.pointee!.current.identity.process == generation)
                    yield unsafe &address.pointee!
                }
            }
        }

        subscript(_ i: Int) -> Entry? {
            precondition(i >= 0 && i < count)
            guard i != active, let generation = unsafe storage[i]?.current.identity.process else { return nil }
            return unsafe Entry(address: storage.baseAddress!.advanced(by: i), generation: generation)
        }

        func install(_ task: consuming Task, at index: Int) {
            precondition(index != active && index >= 0 && index < count)
            precondition(unsafe storage[index] == nil && task.process.pid == UInt64(index + 1))
            unsafe storage[index] = task
        }

        func reap(_ index: Int) {
            self[index]!.task.current.release()
            unsafe storage[index] = nil
        }

        static func run(_ scheduler: inout Scheduler, process: Process, pc: UInt64, stack: UInt64,
                        environment: inout KernelEnvironment) -> UInt64 {
            precondition(scheduler.slots.count == 0)
            var records = unsafe Scheduler.processes.mutableSpan
            return records.withUnsafeMutableBufferPointer { buffer in
                unsafe scheduler.slots.storage = buffer
                defer { scheduler.slots = Directory() }
                return scheduler.dispatch(process, pc: pc, stack: stack, environment: &environment)
            }
        }

        static func dispatch(_ scheduler: inout Scheduler, _ index: Int, cpu: UInt64,
                             job: inout SMP.Job, aio: inout AsyncIO,
                             environment: inout KernelEnvironment) {
            SMP.requireWriter()
            precondition(scheduler.slots.active == nil && index >= 0 && index < scheduler.slots.count)
            scheduler.slots.active = index
            let storage = unsafe scheduler.slots.storage
            unsafe scheduler.runSlice(&storage[index]!, slot: index, cpu: cpu, job: &job,
                                      aio: &aio, environment: &environment)
            scheduler.slots.active = nil
        }
    }

    private var slots = Directory()
    private var jails = Jails()
    private var nfs = NFSControl()
    private var trail = AuditTrail()
    private var accounting = Filesystem.KernelLog()
    // At most 64 process slots. No scan of inactive timers on the hot path.
    private var armed: UInt64 = 0
    private var root = 0
    private var uuids = SystemInfo.UUIDGenerator()
    #if FFCLOCK
    private var feedForward = SystemInfo.FeedForwardClock()
    #endif

    private func sampleVMTotal(_ r: UserFrame, current: borrowing Task) {
        // Only a value read of CTL_VM, VM_TOTAL needs this snapshot.
        // SystemInfo handles size and metadata requests without a scan.
        guard r.x2 != 0, r.x4 == 0 else { return }
        if r.x8 == 202 {
            guard r.x1 & 0xffff_ffff == 2,
                  UserSpace.read(r.x0, 8, { $0.littleWord(at: 0) == (1 << 32 | 2) }) == true else { return }
        } else {
            guard r.x1 == 10 || r.x1 == 11,
                  UserSpace.read(r.x0, r.x1, { $0.equals("vm.vmtotal") || $0.equals("vm.vmtotal.") }) == true
            else { return }
        }

        // The directory excludes the current task during runSlice. During
        // RFSPAWN the borrower holds the current copy of the address map.
        var sample = TopMemory.Tasks()
        sample.virtualPages = current.process.memory.virtual / 4096
        sample.thread(ready: true, priority: current.process.resources.scheduling.rank)
        func add(_ state: State, priority: UInt8, lending: Bool) {
            if case .ready = state, !lending { sample.thread(ready: true, priority: priority) }
            else { sample.thread(ready: false, priority: priority) }
        }
        for i in 0..<slots.count {
            guard let task = slots[i]?.task else { continue }
            if case .zombie = task.state { continue }
            if !task.lendingVM { sample.virtualPages += task.process.memory.virtual / 4096 }
            if !task.stopped {
                add(task.state, priority: task.process.resources.scheduling.rank, lending: task.lendingVM)
            }
        }
        for i in 0..<peerBound {
            guard let peer = threads[i]?.record else { continue }
            let owner = Int(peer.pid) - 1
            if slots[owner]?.task.stopped == true { continue }
            add(peer.state, priority: peer.priority.rank, lending: slots[owner]?.task.lendingVM == true)
        }
        unsafe TopMemory.tasks = sample
    }

    // pget accepts a process ID or a live thread ID above PID_MAX. The
    // three selectors with special arguments must resolve those first.
    private func processDetail(_ r: UserFrame, _ kind: ProcessInfo.Detail, _ id: UInt64,
                               current: borrowing Task) -> ResultCode {
        if kind == .nfds {
            guard id == 0 else { return .error(22) }
            return current.detail(kind, r)
        }
        var pid = id
        if id == current.tid || (kind == .groups && id == 0xffff_ffff) || (kind == .umask && id == 0) {
            pid = current.process.pid
        } else if id > 99999 && id <= Int32.max {
            for i in 0..<slots.count where slots[i]?.task.tid == id {
                if case .zombie = slots[i]?.task.state { return .error(3) }
                pid = UInt64(i + 1)
                break
            }
            if pid == id {
                for i in 0..<peerBound where threads[i]?.record.tid == id {
                    pid = threads[i]!.record.pid
                    break
                }
            }
        }
        if pid == current.process.pid { return current.detail(kind, r) }
        let jail = current.process.jid
        guard pid > 0, pid <= slots.count, let target = slots[Int(pid) - 1]?.task,
              jail == 0 || jail == target.process.jid else { return .error(3) }
        if kind == .umask, case .zombie = target.state { return .error(3) }
        let debug = kind == .umask || kind == .psStrings
        #if MAC_BIBA
        let subject = current.process.credentials.groups.biba
        if let error = subject.signalError(target.process.credentials.groups.biba),
           debug || error == 3 { return .error(error) }
        #endif
        if debug {
            guard current.process.credentials.canDebug(target.process.credentials) else { return .error(1) }
        }
        return target.detail(kind, r)
    }

    private mutating func processInfo(_ r: UserFrame, current: Task) -> ResultCode? {
        let selector = SystemInfo.namedProcessTable(r)
        if r.x8 == 570 && selector == nil { return nil }
        return ProcessInfo.call(r, namedTable: selector, pathname: { pid in
            if pid == 0xffff_ffff || pid == current.process.pid { return current.process.info.image }
            guard pid > 0, pid <= slots.count, let target = slots[Int(pid) - 1]?.task,
                  current.process.jid == 0 || target.process.jid == current.process.jid else { return nil }
            return target.process.info.image
        }, files: { pid, cwdOnly in
            if pid == current.process.pid { return current.process.fs.processFiles(r, cwdOnly: cwdOnly) }
            guard pid > 0, pid <= slots.count, let target = slots[Int(pid) - 1]?.task,
                  current.process.jid == 0 || target.process.jid == current.process.jid else { return .error(3) }
            if case .zombie = target.state { return .error(3) }
            guard current.process.credentials.canDebug(target.process.credentials),
                  current.process.fs.sameRoot(as: target.process.fs) else { return .error(1) }
            return target.process.fs.processFiles(r, cwdOnly: cwdOnly)
        }, detail: { kind, id in
            processDetail(r, kind, id, current: current)
        }) { rows, peers, includeThreads in
            let now = clock_ticks()
            for i in 0..<slots.count where current.process.jid == 0 || slots[i]?.task.process.jid == current.process.jid {
                rows[i] = slots[i]?.task.record(running: false, includeThreads: includeThreads, at: now)
            }
            rows[Int(current.process.pid) - 1] = current.record(running: true, includeThreads: includeThreads, at: now)
            guard peerBound != 0 else { return }
            for i in 0..<peerBound {
                guard let t = threads[i]?.record else { continue }
                let ready: Bool
                if case .ready = t.state { ready = true } else { ready = false }
                let pct = t.cpu.usage.percent(at: now, hz: SystemInfo.frequency)
                if !includeThreads {
                    let slot = Int(t.pid) - 1
                    rows[slot]?.thread.pctCPU &+= pct
                    if ready && rows[slot]?.state == .sleeping { rows[slot]?.state = .runnable }
                    continue
                }
                peers[i] = .init(pid: t.pid, tid: t.tid, name: t.name, priority: t.priority.value,
                                 priorityClass: t.priority.kind.rawValue,
                                 runnable: ready, ioWait: t.state.ioWait, usage: t.threadUsage.snapshot,
                                 pctCPU: pct, sleepSeconds: ready ? 0 : (now &- t.cpu.usage.last) / SystemInfo.frequency,
                                 lastCPU: t.cpu.last)
            }
        }
    }

    // Only the active task mutates a file table in the kernel. Publish
    // before switching tasks, splitting the table, or inspecting a peer.
    // This avoids a full table copy on every operation within a slice.
    private mutating func publishFiles(_ task: borrowing Task) {
        var members = task.process.fs.fileGroup & ~(1 << (task.process.pid - 1))
        while members != 0 {
            let i = members.trailingZeroBitCount
            members &= members - 1
            slots[i]!.task.process.fs.shareFiles(from: task.process.fs)
        }
    }

    private mutating func leaveFiles(_ pid: UInt64, group: UInt64) {
        var members = group & ~(1 << (pid - 1))
        let remaining = members.nonzeroBitCount > 1 ? members : 0
        while members != 0 {
            let i = members.trailingZeroBitCount
            members &= members - 1
            slots[i]!.task.process.fs.fileGroup = remaining
        }
    }

    private mutating func fork(_ parent: inout Task) -> ResultCode {
        let syscall = parent.frame.x8
        let descriptor = syscall == 518 || syscall == 600
        let flags = parent.frame.x1 & 0xffff_ffff
        var empty = false, detached = false, spawning = false, sharing = false
        if syscall == 251 || syscall == 600 {
            var rf = (descriptor ? parent.frame.x2 : parent.frame.x0) & 0xffff_ffff
            let copy: UInt64 = 4, proc: UInt64 = 16, nowait: UInt64 = 64, clear: UInt64 = 4096
            let procdesc: UInt64 = 1 << 28, spawn: UInt64 = 1 << 31
            if rf & spawn != 0 {
                guard rf == spawn else { return .error(22) }
                guard parent.borrowedVM == nil else { return .error(45) }
                spawning = true
                rf = copy | proc | (descriptor ? procdesc : 0)
            }
            // sys/unistd.h: reject unknown flags, RFSTOPPED and RFHIGHPID.
            guard rf & ~0x1ff9_7074 == 0, (rf & procdesc != 0) == descriptor,
                  !descriptor || rf & proc != 0, rf & (copy | clear) != (copy | clear),
                  rf & 0x0ff0_0000 == 0 || rf & 0x80000 != 0,
                  (rf >> 20) & 255 <= 128 else { return .error(22) }
            // No general RFMEM, shared signals, or alternate parent signals.
            guard rf & ~(copy | proc | nowait | clear | procdesc) == 0 else { return .error(45) }
            empty = rf & clear != 0
            detached = rf & nowait != 0
            if rf & proc == 0 {
                if parent.process.fs.fileGroup != 0 && rf & (copy | clear) != 0 {
                    publishFiles(parent)
                    leaveFiles(parent.process.pid, group: parent.process.fs.fileGroup)
                    parent.process.fs.copyFiles(empty: empty)
                } else if empty {
                    parent.process.fs.clearDescriptors()
                    terminalEvents(&parent)
                    wakeIO()
                }
                return .value(0)
            }
            sharing = rf & (copy | clear) == 0
        }
        if descriptor {
            guard flags & ~15 == 0 else { return .error(22) }
        }
        let pid = parent.process.pid
        var count: UInt64 = 1
        var candidates: UInt64 = 0
        // A reaped leader's slot may be empty while the session, process
        // group or reaper subtree still has members. Reserve its identity.
        func reserved(_ id: UInt64) -> UInt64 { id == 0 ? 0 : 1 << (id - 1) }
        var identities = reserved(parent.process.session) | reserved(parent.process.group) | reserved(parent.subtree)
        for i in 0..<slots.count {
            if let uid = slots[i]?.task.process.uid {
                identities |= reserved(slots[i]!.task.process.session) | reserved(slots[i]!.task.process.group)
                identities |= reserved(slots[i]!.task.subtree)
                if uid == parent.process.uid { count += 1 }
            } else if i > root && i + 1 != pid {
                candidates |= 1 << i
            }
        }
        candidates &= ~identities
        guard count < parent.process.resources.processLimit, candidates != 0 else { return .error(35) }
        if let i = UserSpace.firstAvailableTableSlot(candidates) {
            let prepared = spawning ? UserSpace.reserveProcess(i) : UserSpace.clone(into: i)
            guard prepared else { return .error(12) }
            // Snapshot the inherited table before installing a parent-only
            // descriptor. Allocate a thread only once installation succeeds.
            var inherited = parent.process
            inherited.pid = UInt64(i + 1)
            var returnedFD: UInt64?
            if descriptor {
                let ids = parent.process.credentials
                let result = parent.process.fs.installProcess(i, uid: ids.realUID, gid: ids.realGID, flags: flags)
                guard case .value(let fd) = result else {
                    UserSpace.destroy(i)
                    return result
                }
                returnedFD = fd
            }
            var child = Task(process: inherited, frame: parent.frame)
            if sharing {
                parent.process.fs.fileGroup |= (1 << (pid - 1)) | (1 << i)
            }
            #if RACCT
            child.threadLimit = parent.threadLimit
            #endif
            child.attachments = parent.attachments
            if spawning {
                // No page or SysV attachment references are duplicated.
                // Child slot i remains empty until an exec attempt.
                child.borrowedVM = Int(pid) - 1
                parent.lendingVM = true
            } else {
                sharedMemory.inherit(parent.attachments)
                child.process.memory.peak = child.process.memory.resident
                child.process.wireFuture = false
            }
            child.extended = parent.extended
            child.setID = parent.setID
            child.domainPolicy = parent.domainPolicy
            child.cpu.affinity = parent.cpu.affinity
            child.enforceOnExec = parent.enforceOnExec
            child.aslrForce = parent.aslrForce
            child.protection = parent.protection.child
            child.reaper = parent.isReaper ? pid : parent.reaper
            child.subtree = parent.isReaper && pid != root + 1 ? UInt64(i + 1) : parent.subtree
            child.process.ppid = detached ? child.reaper : pid
            if descriptor {
                child.hasDescriptor = true
                child.waitByPID = !detached && flags & 4 == 0 // PD_NOWAITPID
            }
            if child.process.jid != 0 { jails.inherit(child.process.jid) }
            child.process.fs.onFork(empty: empty, sharing: sharing)
            child.process.signals.onFork(dropCaught: spawning)
            child.process.signals.traceNotice = nil
            ResultCode.value(0).apply(to: &child.frame)
            #if arch(x86_64)
            child.frame.x2 = 1
            #else
            child.frame.x1 = 1
            #endif
            if let mask = parent.traceMask, mask & 8 != 0, child.waitByPID {
                child.traceMask = mask
                child.debug.owner = parent.debug.owner
                child.debug.flags = 0x80 // PL_FLAG_CHILD
                child.stop(17)
                parent.debug.childPID = child.process.pid
                notifyJobParent(parent.debug.owner)
            }
            slots.install(child, at: i)
            unsafe SystemInfo.accounting.lastPID = child.process.pid
            unsafe TopMemory.events.fork(syscall: syscall, flags: parent.frame.x0 & 0xffff_ffff,
                                         data: child.process.memory.data, stack: child.process.memory.stack)
            // FreeBSD copies out after fork1 commits. EFAULT leaves both
            // the child and the parent's installed descriptor alive.
            if let returnedFD, !UserSpace.write(parent.frame.x0, 4, { $0.put(0, returnedFD, width: 4) }) {
                return .error(14)
            }
            return .value(child.process.pid)
        }
        return .error(12)
    }

    private mutating func limitUsage(_ r: UserFrame, current: borrowing Task) -> ResultCode {
        let flags = UInt32(truncatingIfNeeded: r.x1)
        guard flags <= 1 else { return .error(22) }
        let process = current.process
        let uid = flags == 0 ? process.credentials.realUID : process.uid
        let which = UInt32(truncatingIfNeeded: r.x0)
        let value: UInt64
        switch which {
        case 0:
            guard SystemInfo.frequency != 0 else { return .error(5) }
            value = (current.processUsage.user &+ current.processUsage.system) / SystemInfo.frequency
        case 1, 4: return .error(6) // RLIMIT_FSIZE and CORE have no live count
        case 2: value = process.memory.data
        case 3: value = process.memory.stack
        case 5: value = process.memory.resident
        case 6: value = UserSpace.lockedBytes
        case 12, 14: value = 0 // No swap reservations or shared umtx
        case 7:
            var count: UInt64 = process.credentials.realUID == uid ? 1 : 0
            for i in 0..<slots.count where slots[i]?.task.process.credentials.realUID == uid { count += 1 }
            value = count
        case 8: value = process.fs.openCount
        case 9: return .error(6) // No per-UID socket-buffer accounting
        case 10: value = process.memory.virtual
        case 11, 13, 15: value = Filesystem.usage(which, uid: uid)
        default: return .error(22)
        }
        return UserSpace.write(r.x2, 8) { $0.put(0, value) } ? .value(0) : .error(14)
    }

    private mutating func wait(_ task: inout Task) -> ResultCode? {
        guard let request = WaitRequest(task.frame, group: task.process.group) else { return .error(22) }
        var live: (pid: UInt64, uid: UInt64)?
        for i in 0..<slots.count {
            guard let child = slots[i]?.task, child.waitByPID, request.matches(child.process) else { continue }
            // Followed descendants report trace stops and exit first to
            // their debugger. Their real parent retains its final wait.
            if child.debug.owner != 0 && child.debug.owner != task.process.pid {
                if child.process.ppid == task.process.pid { live = (child.process.pid, child.process.uid) }
                continue
            }
            guard child.process.ppid == task.process.pid || child.debug.owner == task.process.pid else { continue }
            let status: UInt16
            let exited: Bool
            var total = child.usage
            if case .zombie(let code) = child.state {
                guard request.options & 16 != 0 else { continue }
                status = code
                exited = true
                // FreeBSD adds descendants into p_ru at exit and separately
                // reports p_cru in wait6. Only the rolled-up value is reaped.
                total.add(child.children)
            } else {
                live = (child.process.pid, child.process.uid)
                guard let event = child.jobEvent, request.options & child.waitEventMask != 0 else { continue }
                status = event
                exited = false
            }
            // kern_wait6 consumes the event before the syscall's copyout.
            if request.options & 8 == 0 {
                if exited {
                    slots[i]?.task.debug.owner = 0
                    task.process.signals.reap(child.process.pid)
                    if task.peers > 0 {
                        for j in 0..<peerBound where threads[j]?.record.pid == task.process.pid {
                            threads[j]?.record.pending.reap(child.process.pid)
                        }
                    }
                    if child.process.ppid != task.process.pid {
                        notifyExit(child, status, to: child.process.ppid)
                    } else {
                        task.children.add(total)
                        if child.hasDescriptor {
                            // Descriptor readers retain exit data after waitpid,
                            // but the process has left its reaper's list.
                            slots[i]?.task.waitByPID = false
                            slots[i]?.task.reaper = 0
                            slots[i]?.task.subtree = 0
                        } else { slots.reap(i) }
                    }
                } else { slots[i]?.task.jobEvent = nil }
            }
            return request.report(child.process, code: status, exited: exited,
                                  exitValue: child.exitValue, total: total, children: child.children,
                                  trapped: child.traced && child.stopped)
        }
        guard let live else { return .error(10) }
        return request.noEvent(pid: live.pid, uid: live.uid)
    }

    // kern_procctl.c protect_set. P_PROTECTED excludes a process from
    // selection by an overcommit killer. This VM currently returns ENOMEM
    // to a failed allocation and never kills a different process for it.
    // Preserve the state across exec and expose it in KERN_PROC.
    private mutating func protect(_ r: UserFrame, current: inout Task) -> ResultCode {
        let flags: UInt32
        let group: Bool
        let target: UInt64
        if r.x8 == 75 { // MADV_PROTECT ignores address and length.
            flags = 1
            group = false
            target = current.process.pid
        } else {
            guard let value = UserSpace.read(r.x3, 4, { bytes in
                var value: UInt32 = 0
                for i in 0..<4 { value |= UInt32(bytes[i]) << (8 * i) }
                return value
            }) else { return .error(14) }
            flags = value
            switch UInt32(truncatingIfNeeded: r.x0) {
            case 0: group = false // P_PID
            case 2: group = true  // P_PGID
            default: return .error(22)
            }
            target = !group && r.x1 == 0 ? current.process.pid : r.x1
        }
        // The running task has been taken out of its slot. Include it
        // explicitly in group and descendant walks. No scheduling occurs
        // between identifying the process tree and applying the flags.
        let active = Int(current.process.pid - 1)
        var parents = ProcessSlots<UInt64>(repeating: 0)
        var available: UInt64 = 0
        var selected: UInt64 = 0
        for i in 0..<slots.count {
            let pgid: UInt64
            if i == active {
                pgid = current.process.group
                parents[i] = current.process.ppid
            } else {
                guard let task = slots[i]?.task else { continue }
                if case .zombie = task.state { continue }
                #if MAC_BIBA
                if current.process.credentials.groups.biba.signalError(task.process.credentials.groups.biba) != nil {
                    continue
                }
                #endif
                pgid = task.process.group
                parents[i] = task.process.ppid
            }
            let bit = UInt64(1) << i
            available |= bit
            if (group ? pgid : UInt64(i + 1)) == target { selected |= bit }
        }
        guard selected != 0 else { return .error(3) }
        let op = flags & 15
        guard (op == 1 || op == 2) && flags & ~0x3f == 0 else { return .error(22) }
        guard current.process.uid == 0 && current.process.jid == 0 else { return .error(1) }
        if flags & 0x10 != 0 { // PPROT_DESCEND
            var previous: UInt64 = 0
            while previous != selected {
                previous = selected
                for i in 0..<slots.count where parents[i] > 0 && parents[i] <= slots.count {
                    if selected & (1 << (parents[i] - 1)) != 0 { selected |= UInt64(1) << i }
                }
            }
        }
        selected &= available
        while selected != 0 {
            let i = selected.trailingZeroBitCount
            selected &= selected - 1
            if i == active { current.protection.apply(flags) }
            else { slots[i]?.task.protection.apply(flags) }
        }
        return .value(0)
    }

    private mutating func groupCall(_ r: UserFrame, _ process: inout Process) -> ResultCode {
        let pid = r.x0 == 0 ? process.pid : r.x0 & 0xffff_ffff
        guard pid > 0, pid <= slots.count else { return .error(3) }
        let index = Int(pid) - 1
        guard let target = pid == process.pid ? process : slots[index]?.task.process else { return .error(3) }
        if r.x8 == 207 || r.x8 == 310 { return .value(r.x8 == 207 ? target.group : target.session) }
        if pid != process.pid {
            guard target.ppid == process.pid else { return .error(3) }
            if slots[index]?.task.execed == true { return .error(13) }
        }
        let group = r.x1 == 0 ? pid : r.x1 & 0xffff_ffff
        guard group <= Int32.max else { return .error(22) }
        guard target.session == process.session, pid != target.session else { return .error(1) }
        if group != pid && group != process.group {
            var found = false
            for i in 0..<slots.count where slots[i]?.task.process.group == group {
                if slots[i]?.task.process.session == process.session { found = true; break }
            }
            if !found { return .error(1) }
        }
        if pid == process.pid { process.group = group }
        else { slots[index]?.task.process.group = group }
        return .value(0)
    }

    // Wake the CPUs that own the saved continuation immediately. An
    // event racing a secondary's transition to sleep leaves a notification.
    private mutating func wakeIO(_ change: Filesystem.IOChange = .rescan) {
        let targets = ThreadHandle.wakeIO(change)
        if targets != 0 { wakeCPUs(targets) }
    }

    private var messages = SysVMessages()
    private var sharedMemory = SysVSharedMemory()

    // Every queue shares the same bounded pool of headers and segments.
    // Retrying in the waiter's address space also handles late IPC_RMID.
    private mutating func wakeMessages() {
        if peerBound > 0 {
            for i in 0..<peerBound {
                if case .message = threads[i]?.record.state { threads[i]?.record.state = .ready }
            }
        }
        for i in 0..<slots.count {
            if case .message = slots[i]?.task.state { slots[i]?.task.state = .ready }
        }
    }

    // A matching signal resumes the wait in its owning address space,
    // before normal handler delivery. A different unblocked signal still
    // interrupts the syscall. No change to the saved signal mask is needed.
    private static func notify(_ t: inout Thread, using signals: borrowing SignalState) {
        if let set = t.waitingSignals, signals.matching(set) != nil {
            t.state = .ready
            t.retry = true
        } else if signals.ready {
            interrupt(&t, restartIO: signals.restartsIO)
        }
    }

    @discardableResult
    private mutating func post(_ signal: UInt64, to index: Int, notice: SignalNotice = .init()) -> Bool {
        // Finishing a child already wakes waiters. Most parents ignore
        // SIGCHLD, so check that disposition before queuing a notice.
        if signal == 20 && slots[index]?.task.process.signals.ignored(20) == true {
            Kqueue.postSignal(signal, to: slots[index]?.task.process.signals.kqueueOwner ?? 0)
            return true
        }
        guard let entry = slots[index] else { return true }
        if case .zombie = entry.task.state { return true }
        let accepted = postProcess(signal, to: &entry.task.process, notice: notice)
        if entry.task.process.signals.ready || entry.task.waitingSignals != nil {
            entry.task.notifySelected()
        }
        return accepted
    }

    @discardableResult
    private mutating func postProcess(_ signal: UInt64, to process: inout Process,
                                      notice: SignalNotice = .init()) -> Bool {
        if !process.signals.block.contains(signal) {
            return process.signals.post(signal, notice: notice)
        }
        if peerBound > 0 {
            for i in 0..<peerBound where threads[i]?.record.pid == process.pid {
                guard let t = threads[i]?.record, !t.mask.contains(signal) || t.waitingSignals?.contains(signal) == true
                else { continue }
                return Self.postPeer(signal, to: &threads[i]!.record, using: &process.signals, notice: notice)
            }
        }
        return process.signals.post(signal, deferred: true, notice: notice)
    }

    private static func postPeer(_ signal: UInt64, to t: inout Thread, using signals: inout SignalState,
                                 notice: SignalNotice) -> Bool {
        swap(&signals.pending, &t.pending)
        swap(&signals.block, &t.mask)
        let accepted = signals.post(signal, notice: notice)
        notify(&t, using: signals)
        swap(&signals.block, &t.mask)
        swap(&signals.pending, &t.pending)
        return accepted
    }

    private mutating func notifyQueue(_ event: PosixMQ.Notice, current task: inout Task) {
        let notice = SignalNotice(mqd: UInt32(event.fd), value: event.value)
        let i = Int(event.pid) - 1
        if event.pid == task.process.pid {
            if let tid = event.tid {
                _ = send(event.signal, to: tid, in: &task, from: task.tid, notice: notice)
            } else { postProcess(event.signal, to: &task.process, notice: notice) }
        } else {
            _ = signalOther(event.signal, i, thread: event.tid, current: &task, notice: notice)
        }
    }

    // The recipient is either the queue's registered subscriber or a
    // process already checked by thr_kill2. A missing TID must not wake
    // an unrelated thread or change the job's state.
    private mutating func signalOther(_ signal: UInt64, _ i: Int, thread: UInt64?,
                                      current task: inout Task, notice: SignalNotice) -> ResultCode {
        guard let parent = slots[i]?.task.process.ppid else { return .error(3) }
        if case .zombie = slots[i]?.task.state { return .error(3) }
        let changed: Bool
        if let thread {
            let entry = slots[i]!
            let result = send(signal, to: thread, in: &entry.task, from: task.tid, notice: notice)
            guard case .value = result else { return result }
            changed = resumeJob(signal, i)
            if changed && entry.task.hasDescriptor { wakeProcessWaiters(i) }
        } else {
            guard let event = sendToSlot(signal, i, notice: notice) else { return .error(35) }
            changed = event
        }
        if changed && slots[i]?.task.waitByPID == true {
            if parent == task.process.pid {
                if task.process.signals.wantsJobEvents { postProcess(20, to: &task.process) }
            } else { notifyJobParent(parent) }
        }
        return .value(0)
    }

    private mutating func notifyJobParent(_ pid: UInt64) {
        guard pid > 0 else { return }
        let i = Int(pid) - 1
        if slots[i]?.task.process.signals.wantsJobEvents == true { post(20, to: i) }
        wakeParent(pid)
    }

    private mutating func notifyExit(_ child: borrowing Task, _ status: UInt16, to pid: UInt64) {
        guard pid > 0, child.waitByPID else { return }
        post(20, to: Int(pid) - 1,
             notice: SignalNotice(child: child.process, status: status, exitValue: child.exitValue))
        wakeParent(pid)
    }

    // waitpid can be sleeping in a peer, including when SIGCHLD is ignored.
    private mutating func wakeParent(_ pid: UInt64) {
        let i = Int(pid) - 1
        if case .waiting = slots[i]?.task.state { slots[i]?.task.state = .ready }
        if peerBound > 0 {
            for j in 0..<peerBound where threads[j]?.record.pid == pid {
                if case .waiting = threads[j]?.record.state { threads[j]?.record.state = .ready }
            }
        }
    }

    // SIGCONT wakes a stopped process even when masked or ignored. SIGKILL
    // must let the target run to take the fatal signal, without a continue event.
    private mutating func resumeJob(_ signal: UInt64, _ i: Int) -> Bool {
        guard signal == 19 || signal == 9, slots[i]?.task.stopped == true else { return false }
        // SIGCONT cannot substitute for PT_CONTINUE on a trace stop.
        if signal == 19 && slots[i]?.task.traced == true { return false }
        if signal == 9 {
            // A killed tracee must not execute a saved syscall entry or
            // attempt to report a second stop before taking SIGKILL.
            slots[i]?.task.debug.resumeEntry = false
            slots[i]?.task.debug.executing = false
            slots[i]?.task.debug.resumeSignal = false
            slots[i]?.task.process.signals.traceNotice = nil
        }
        slots[i]?.task.stopped = false
        slots[i]?.task.jobEvent = signal == 19 ? 19 : nil
        return signal == 19
    }

    // True when a stop or resume needs to be reported to the parent.
    // nil means the sigqueue payload could not be queued.
    private mutating func sendToSlot(_ signal: UInt64, _ i: Int, notice: SignalNotice = .init()) -> Bool? {
        var changed = false
        if slots[i]?.task.process.signals.takeStop(signal) == true {
            if slots[i]?.task.stopped == false {
                slots[i]?.task.stop(UInt16(signal))
                changed = true
            }
        } else {
            changed = resumeJob(signal, i)
            guard post(signal, to: i, notice: notice) else { return nil }
        }
        if changed && slots[i]?.task.hasDescriptor == true { wakeProcessWaiters(i) }
        return changed
    }

    private mutating func compare(_ r: UserFrame, caller: borrowing Process) -> ResultCode {
        let a = r.x0 & 0xffff_ffff, b = r.x1 & 0xffff_ffff
        for i in 0..<2 {
            let pid = i == 0 ? a : b
            if pid == caller.pid { continue }
            guard pid > 0, pid <= slots.count else { return .error(3) }
            let index = Int(pid - 1)
            guard let target = slots[index]?.task else { return .error(3) }
            if case .zombie = target.state { return .error(3) }
            guard caller.credentials.canDebug(target.process.credentials) else { return .error(1) }
        }
        switch r.x2 & 0xffff_ffff {
        case 100, 101:
            let left = a == caller.pid ? caller.fs : slots[Int(a - 1)]!.task.process.fs
            let right = b == caller.pid ? caller.fs : slots[Int(b - 1)]!.task.process.fs
            return left.compareFile(r.x3, with: right, r.x4, object: r.x2 & 0xffff_ffff == 101)
        case 102...104:
            if r.x2 & 0xffff_ffff == 102 { // KCMP_FILES
                let members = a == caller.pid ? caller.fs.fileGroup : slots[Int(a - 1)]!.task.process.fs.fileGroup
                if members & (1 << (b - 1)) != 0 { return .value(0) }
            }
            return .value(a == b ? 0 : (a < b ? 1 : 2))
        default: return .error(22)
        }
    }

    // Like kern_abort2, never return to the caller. A malformed request
    // kills the process. Keep terminal control sequences out of serial logs.
    private static func abortSignal(_ r: UserFrame, pid: UInt64) -> UInt16 {
        let count = r.x1 & 0xffff_ffff
        Console.write("abort2 pid=")
        Console.hex(pid)
        defer { Console.write("\n") }
        guard count <= 16 else { return 9 }
        if count != 0 && !UserSpace.accessible(r.x2, count * 8) { return 9 }
        if r.x0 != 0 {
            Console.write(" ")
            guard UserSpace.string(r.x0, limit: 128, { text in
                for i in 0..<text.count { uart_write((32...126).contains(text[i]) ? text[i] : 63) }
                return true
            }) == true else { return 9 }
        }
        if count != 0 {
            guard UserSpace.read(r.x2, count * 8, { args in
                for i in 0..<Int(count) {
                    Console.write(" ")
                    Console.hex(args.littleWord(at: 8 * i))
                }
                return true
            }) == true else { return 9 }
        }
        return 6
    }

    private mutating func kill(_ r: UserFrame, _ process: inout Process) -> ResultCode {
        let id = Int64(Int32(truncatingIfNeeded: r.x0))
        let signal = r.x1 & 0xffff_ffff
        guard signal <= 128 else { return .error(22) }
        let queued = r.x8 == 456
        guard !queued || id > 0 else { return .error(22) }
        let notice = SignalNotice(queued ? SignalNotice.queued : SignalNotice.user, from: process,
                                  value: queued ? r.x2 : 0)
        func matches(_ target: Process) -> Bool {
            if process.jid != 0 && target.jid != process.jid { return false }
            switch id {
            case 0: return target.group == process.group
            case -1: return target.pid > 1 && target.pid != process.pid
            case ..<(-1): return target.group == -id
            default: return target.pid == id
            }
        }
        var matched = false, denied = false
        if matches(process) {
            guard postProcess(signal, to: &process, notice: notice) else { return .error(35) }
            matched = true
        }
        for i in 0..<slots.count {
            guard let target = slots[i]?.task.process, matches(target) else { continue }
            #if MAC_BIBA
            if let code = process.credentials.groups.biba.signalError(target.credentials.groups.biba) {
                if id > 0 { return .error(code) }
                continue
            }
            #endif
            if process.uid != 0 && target.uid != process.uid { denied = true; continue }
            matched = true
            if case .zombie = slots[i]?.task.state { continue }
            guard let changed = sendToSlot(signal, i, notice: notice) else { return .error(35) }
            if changed {
                if target.ppid == process.pid {
                    if process.signals.wantsJobEvents { postProcess(20, to: &process) }
                } else { notifyJobParent(target.ppid) }
            }
        }
        return matched ? .value(0) : .error(denied ? 1 : 3)
    }

    private mutating func terminalEvents(_ current: inout Task) {
        if let resize = Filesystem.resizedConsole() {
            if current.process.group == resize.group && current.process.fs.controllingTTY?.device == resize.device {
                postProcess(28, to: &current.process)
            }
            for i in 0..<slots.count where slots[i]?.task.process.group == resize.group {
                if slots[i]?.task.process.fs.controllingTTY?.device == resize.device { post(28, to: i) }
            }
        }
        while let event = Pseudoterminal.nextEvent() {
            // A reused PID or a terminal slot recycled by another session
            // must never identify a target by process-group number alone.
            if current.process.group == event.group && current.process.fs.controls(event.terminal) {
                postProcess(event.signal, to: &current.process)
            }
            for i in 0..<slots.count where slots[i]?.task.process.group == event.group {
                guard slots[i]?.task.process.fs.controls(event.terminal) == true else { continue }
                if case .zombie = slots[i]?.task.state { continue }
                if slots[i]?.task.process.signals.takeStop(event.signal) == true {
                    if slots[i]?.task.stopped == false, let parent = slots[i]?.task.process.ppid {
                        slots[i]?.task.stop(UInt16(event.signal))
                        if slots[i]?.task.hasDescriptor == true { wakeProcessWaiters(i) }
                        notifyJobParent(parent)
                    }
                } else {
                    post(event.signal, to: i)
                }
            }
        }
    }

    // A lender cannot exit or be reaped until released. The scheduler
    // delivers pending signals only when its own slot next runs.
    private mutating func saveMap(_ task: borrowing Task) {
        guard let owner = task.borrowedVM else { return }
        slots[owner]!.task.process.updateMap(from: task.process)
        slots[owner]!.task.attachments = task.attachments
    }

    private mutating func detachMap(_ task: inout Task) {
        if let owner = task.borrowedVM {
            slots[owner]!.task.lendingVM = false
            task.borrowedVM = nil
            task.attachments = .init(repeating: nil)
        } else {
            sharedMemory.discard(&task.attachments)
        }
    }

    // Acquiring a reaper affects future forks only. Releasing it or
    // exiting hands its whole reap list to the next reaper up the tree.
    private mutating func abandonReaper(_ task: inout Task) {
        task.isReaper = false
        for i in 0..<slots.count where slots[i]?.task.reaper == task.process.pid {
            slots[i]?.task.reaper = task.reaper
            slots[i]?.task.subtree = task.subtree
        }
    }

    private mutating func reapControl(_ r: UserFrame, _ task: inout Task) -> ResultCode {
        let cmd = r.x2 & 0xffff_ffff, caller = task.process.pid
        guard r.x0 & 0xffff_ffff == 0 else { return .error(22) }
        let target = r.x1 == 0 ? caller : r.x1
        let owner: UInt64
        if target == caller {
            owner = task.isReaper ? caller : task.reaper
        } else {
            guard target <= slots.count, let other = slots[Int(target) - 1]?.task,
                  task.process.jid == 0 || task.process.jid == other.process.jid else { return .error(3) }
            if case .zombie = other.state { return .error(3) }
            guard cmd == 4 else { return .error(1) }
            owner = other.isReaper ? target : other.reaper
        }
        if cmd <= 3 {
            guard r.x3 == 0 else { return .error(22) }
            if cmd == 2 {
                guard !task.isReaper else { return .error(16) }
                task.isReaper = true
            } else {
                guard task.isReaper, caller != root + 1 else { return .error(22) }
                abandonReaper(&task)
            }
            return .value(0)
        }
        if cmd == 4 {
            var children: UInt64 = 0, descendants: UInt64 = 0, first: UInt64 = 0xffff_ffff
            for i in 0..<slots.count {
                let pid = UInt64(i + 1)
                let parent: UInt64
                if pid == caller {
                    guard task.reaper == owner else { continue }
                    parent = task.process.ppid
                } else {
                    guard let entry = slots[i]?.task, entry.reaper == owner,
                          task.process.jid == 0 || task.process.jid == entry.process.jid else { continue }
                    parent = entry.process.ppid
                }
                if descendants == 0 || (children == 0 && parent == owner) { first = pid }
                if parent == owner { children += 1 }
                descendants += 1
            }
            let flags: UInt64 = (owner == target ? 1 : 0) | (owner == root + 1 ? 2 : 0)
            return UserSpace.write(r.x3, 80) { bytes in
                bytes.update(repeating: 0)
                bytes.put(0, flags, width: 4)
                bytes.put(4, children, width: 4)
                bytes.put(8, descendants, width: 4)
                bytes.put(12, owner, width: 4)
                bytes.put(16, first, width: 4)
            } ? .value(0) : .error(14)
        }
        guard owner == caller else { return .error(45) }
        guard let args = UserSpace.read(r.x3, cmd == 5 ? 72 : 80, { bytes in
            func field(_ offset: Int, _ length: Int = 4) -> UInt64 {
                var n: UInt64 = 0
                for i in 0..<length { n |= UInt64(bytes[offset + i]) << (8 * i) }
                return n
            }
            return (field(0), field(4), cmd == 5 ? field(64, 8) : field(8))
        }) else { return .error(14) }
        if cmd == 5 {
            var count: UInt64 = 0
            for i in 0..<slots.count {
                guard count < args.0, let entry = slots[i]?.task, entry.reaper == owner,
                      task.process.jid == 0 || task.process.jid == entry.process.jid else { continue }
                var flags: UInt64 = 1
                if entry.process.ppid == owner { flags |= 2 }
                if entry.isReaper { flags |= 4 }
                if case .zombie = entry.state { flags |= 8 }
                if entry.stopped { flags |= 16 }
                let (out, overflow) = args.2.addingReportingOverflow(count * 72)
                guard !overflow, UserSpace.write(out, 72, { bytes in
                    bytes.update(repeating: 0)
                    bytes.put(0, UInt64(i + 1), width: 4)
                    bytes.put(4, entry.subtree, width: 4)
                    bytes.put(8, flags, width: 4)
                }) else { return .error(14) }
                count += 1
            }
            return .value(0)
        }
        guard (1...128).contains(args.0), args.1 <= 2 else { return .error(22) }
        var killed: UInt64 = 0, failed: UInt64 = 0xffff_ffff
        var result = ResultCode.error(3)
        // REAPER_KILL_CHILDREN follows parent links, including children
        // born before ACQUIRE. Otherwise descend into nested reap lists,
        // applying the optional subtree filter only to the outer list.
        var pending: UInt64 = 1 << (owner - 1)
        var targets: UInt64 = 0
        while pending != 0 {
            let leader = UInt64(pending.trailingZeroBitCount + 1)
            pending &= pending - 1
            for i in 0..<slots.count {
                guard let child = slots[i]?.task else { continue }
                if case .zombie = child.state { continue }
                if args.1 == 1 {
                    if child.process.ppid != owner { continue }
                } else {
                    if child.reaper != leader { continue }
                    if leader == owner && args.1 == 2 && child.subtree != args.2 { continue }
                    if child.isReaper { pending |= 1 << i }
                }
                targets |= 1 << i
            }
        }
        while targets != 0 {
            let i = targets.trailingZeroBitCount
            targets &= targets - 1
            var request = r
            request.x8 = 37
            request.x0 = UInt64(i + 1)
            request.x1 = args.0
            let delivered = kill(request, &task.process)
            if case .value = delivered {
                killed += 1
                result = .value(0)
            } else if failed == 0xffff_ffff {
                failed = request.x0
                if killed == 0 { result = delivered }
            }
        }
        guard UserSpace.write(r.x3, 80, { bytes in
            bytes.put(12, killed, width: 4)
            bytes.put(16, failed, width: 4)
        }) else { return .error(14) }
        return result
    }

    // A user job can answer getppid without entering exclusive dispatch. Retire only
    // the affected child's snapshot before publishing its new parent.
    private mutating func reparent(_ index: Int, to adopter: UInt64) {
        guard let child = slots[index], child.task.process.ppid != adopter else { return }
        SMP.waitForReaders(child.task.borrowedVM ?? index)
        slots[index]?.task.process.ppid = adopter
    }

    private mutating func finish(_ task: inout Task, _ status: UInt16) {
        SMP.quiesce(task.execution.vmSlot)
        if task.process.jid != 0 { jails.leave(task.process.jid) }
        #if NETWORK
        if task.retry && task.frame.x8 == 154 { Network.stopLockService(task.tid) }
        #endif
        task.userTrace.close()
        accounting.record(task.process, usage: task.processUsage, start: task.started,
                          forked: task.process.pid != root + 1 && !task.execed, status: status)
        #if GRAPHICS && STORAGE && MULTIUSER && !FRAMEBUFFER
        if task.desktopSession { Display.rootSession(false) }
        #endif
        discardThreads(&task)
        if peerBound > 0 {
            for i in 0..<peerBound {
                if case .waiting = threads[i]?.record.state { threads[i]?.record.state = .ready }
            }
        }
        armed &= ~(1 << (task.process.pid - 1))
        let sharing = task.process.fs.fileGroup != 0
        if sharing {
            publishFiles(task)
            leaveFiles(task.process.pid, group: task.process.fs.fileGroup)
        }
        task.process.fs.onExit(sharing: sharing)
        terminalEvents(&task)
        let pid = task.process.pid
        Filesystem.systemV { $0.exit(pid) }
        saveMap(task)
        UserSpace.destroy(Int(pid) - 1)
        detachMap(&task)
        task.traceMask = nil
        task.state = .zombie(status)
        Kqueue.exited(pid, status)
        if task.isReaper && pid != root + 1 { abandonReaper(&task) }
        let waiter = task.debug.owner == 0 ? task.process.ppid : task.debug.owner
        notifyExit(task, status, to: waiter)
        for i in 0..<slots.count {
            let lostDebugger = slots[i]?.task.debug.owner == pid
            if lostDebugger {
                slots[i]?.task.debug.owner = 0
                if slots[i]?.task.traced == true {
                    slots[i]?.task.traceMask = nil
                    _ = sendToSlot(9, i)
                }
            }
            let orphaned = slots[i]?.task.process.ppid == pid
            if orphaned {
                guard let adopter = slots[i]?.task.reaper, adopter != 0 else { continue }
                reparent(i, to: adopter)
            }
            if orphaned || lostDebugger, case .zombie(let code) = slots[i]?.task.state {
                // FreeBSD 15.2 clears P_TRACED on exit. A debugger dying
                // with an unreaped zombie therefore leaves it to the
                // reaper, even when the original parent is still alive.
                if lostDebugger, let adopter = slots[i]?.task.reaper, adopter != 0 {
                    reparent(i, to: adopter)
                }
                // A live debugger gets the first wait and has already
                // received SIGCHLD. Defer any new parent's notice until then.
                if let child = slots[i]?.task, child.debug.owner == 0 {
                    notifyExit(child, code, to: child.process.ppid)
                }
                continue
            }
            if orphaned {
                slots[i]?.task.waitByPID = true
                if slots[i]?.task.traced == true { continue }
                if let signal = slots[i]?.task.deathSignal, signal != 0, sendToSlot(signal, i) == true {
                    notifyJobParent(slots[i]!.task.process.ppid)
                }
            }
            if case .waiting = slots[i]?.task.state { slots[i]?.task.state = .ready }
        }
        wakeIO()
    }

    private mutating func terminateJail(_ jid: UInt64) {
        for i in 0..<slots.count where slots[i]?.task.process.jid == jid {
            _ = sendToSlot(9, i)
        }
        wakeIO()
    }

    // Prepare one CPU-private return frame. No borrow of a task, thread
    // cell or open file survives the end of the exclusive borrow.
    @inline(never)
    private func prepare(_ task: inout Task, slot activeSlot: Int, cpu: UInt64, job: inout SMP.Job) {
        precondition(!task.cpu.running && task.cpu.affinity & (1 << cpu) != 0)
        task.cpu.running = true
        task.cpu.last = UInt8(cpu)
        let solo = hasRealtime || task.traced || task.lendingVM || task.borrowedVM != nil
        #if ABI_OBSERVE
        let batch: UInt64 = 0
        #else
        let batch = max(1, SystemInfo.frequency / 100)
        #endif
        job = SMP.Job()
        job.identity = task.current.identity
        job.frame = task.frame
        job.pid = task.process.pid
        job.ppid = task.process.ppid
        job.tid = task.tid
        job.vmSlot = task.borrowedVM ?? activeSlot
        job.realUID = task.process.credentials.realUID
        job.effectiveUID = task.process.credentials.uid
        job.realGID = task.process.credentials.realGID
        job.effectiveGID = task.process.credentials.groups.effective
        job.setugid = task.process.credentials.setugid
        if !solo && task.peers == 0 {
            job.copyoutSlot = activeSlot
            job.stackBytes = task.process.memory.stack
            job.clockFrequency = SystemInfo.frequency
            job.clockEpochTicks = SystemInfo.monotonicEpochTicks
            job.wallClock = SystemInfo.wall
            if let hint = task.cpu.preadHint {
                #if FULL_BASE && !NATIVE_DISK
                if hint & SMP.sequentialReadTag != 0 {
                    let fd = hint & ~SMP.sequentialReadTag
                    if let ticket = task.process.fs.workerImmutableRead(fd) {
                        job.immutableRead = ticket
                        job.immutableOffset = ticket.offset
                    }
                } else if hint & SMP.fstatTag != 0 {
                    job.stat = task.process.fs.workerFstat(hint & ~SMP.fstatTag)
                } else {
                    if let payload = task.process.fs.workerImmutablePread(hint) {
                        job.preadDescriptor = hint
                        job.preadPayload = payload
                    }
                }
                #elseif NATIVE_DISK
                if hint & SMP.sequentialReadTag != 0 {
                    let fd = hint & ~SMP.sequentialReadTag
                    if let (ticket, payload) = task.process.fs.workerNativeRead(fd) {
                        job.nativeRead = ticket
                        job.nativePread = payload
                        job.immutableOffset = ticket.offset
                    }
                } else if hint & SMP.fstatTag != 0 {
                    job.stat = task.process.fs.workerFstat(hint & ~SMP.fstatTag)
                } else if let snapshot = task.process.fs.workerNativePread(hint) {
                    job.preadDescriptor = hint
                    job.nativePread = snapshot
                }
                #else
                if hint & SMP.fstatTag != 0 {
                    job.stat = task.process.fs.workerFstat(hint & ~SMP.fstatTag)
                } else if let payload = task.process.fs.workerImmutablePread(hint) {
                    job.preadDescriptor = hint
                    job.preadPayload = payload
                }
                #endif
            }
        }
        job.batchTicks = !solo && task.traceMask == nil ? batch : 0
        job.version = SMP.version(job.vmSlot)
        job.ticket = SMP.snapshotTicket
    }

    private mutating func collect(_ job: borrowing SMP.Job, in task: inout Task, cpu: UInt64) {
        let identity = job.identity, origin = job.trapCPU
        precondition(identity == task.current.identity && task.cpu.running && origin == cpu)
        task.cpu.running = false
        task.cpu.trapCPU = job.trapCPU
        task.frame = job.frame
        #if FULL_BASE && !NATIVE_DISK
        if let ticket = job.immutableRead, job.immutableOffset != ticket.offset {
            task.process.fs.commitWorkerImmutableRead(ticket, to: job.immutableOffset)
        }
        #endif
        #if NATIVE_DISK
        if let ticket = job.nativeRead, job.immutableOffset != ticket.offset {
            task.process.fs.commitWorkerNativeRead(ticket, to: job.immutableOffset)
        }
        #endif
        task.threadUsage.user &+= job.ticks
        task.threadUsage.system &+= job.systemTicks
        task.processUsage.user &+= job.ticks
        task.processUsage.system &+= job.systemTicks
        task.cpu.usage.charge(until: job.stop, ticks: job.ticks &+ job.systemTicks, hz: SystemInfo.frequency)
        unsafe SystemInfo.accounting.user(job.ticks, on: Int(cpu), nice: task.process.resources.nice > 0)
        unsafe SystemInfo.accounting.system(job.systemTicks, on: Int(cpu))
        for i in 0..<job.transfers.count where job.transfers[i] != 0 {
            let number = Int(SMP.LiveCall.calls[i].rawValue)
            unsafe TopMemory.events.dispatched[Int(cpu)][number] &+= job.transfers[i]
            unsafe TopMemory.events.syscalls &+= job.transfers[i]
        }
        task.threadUsage.faults &+= job.privateFaults
        task.processUsage.faults &+= job.privateFaults
        unsafe TopMemory.events.faults &+= job.privateFaults
        unsafe TopMemory.events.traps &+= job.privateFaults
        unsafe TopMemory.events.syscalls &+= job.fastCalls
        unsafe TopMemory.events.smpFastCalls[Int(cpu)] &+= job.fastCalls
    }

    private mutating func runSlice(_ task: inout Task, slot activeSlot: Int, cpu: UInt64,
                                   job: inout SMP.Job, aio: inout AsyncIO,
                                   environment: inout KernelEnvironment) {
        // The uniprocessor can retain the task across user entry. On SMP
        // this function always returns to the per-CPU loop before entry.
        let independent = SMP.userCount > 1
        let returning = job.identity != nil
        let staleFault = returning && job.pageFault && job.version != SMP.version(job.vmSlot)
        if returning {
            collect(job, in: &task, cpu: cpu)
            job.identity = nil
        }
        var since = clock_ticks()
        let began = since
        let initialThread = task.tid
        SMP.bind(cpu, task.execution)
        defer { _ = SMP.unbind(cpu) }
        let savedExit = returning || task.debug.resumeEntry
        var yielded = false
        defer {
            // A signal can arrive after a worker trap or trace stop, before its
            // saved syscall runs. Re-check it after that syscall installs
            // its wait, just as if the signal had arrived one step later.
            if savedExit && job.identity == nil && task.tid == initialThread && task.process.signals.ready {
                task.notifySelected()
            }
            if task.process.fs.fileGroup != 0 { publishFiles(task) }
            let end = clock_ticks()
            let ticks = end &- since
            task.processUsage.system &+= ticks
            if task.tid == initialThread {
                task.cpu.usage.charge(until: end, ticks: end &- began, hz: SystemInfo.frequency)
                task.threadUsage.system &+= ticks
                if independent && task.realtimeOrder != 0 {
                    if case .ready = task.state, !yielded {
                        if task.process.resources.scheduling.kind == .roundRobin &&
                            end &- task.cpu.rrStarted >= SystemInfo.frequency / 100 {
                            task.realtimeOrder = 0
                        }
                    } else { task.realtimeOrder = 0 }
                }
                if job.identity != nil { /* same slice continues in user mode */ }
                else if case .ready = task.state, !yielded && !task.stopped {
                    task.threadUsage.involuntary &+= 1
                    task.processUsage.involuntary &+= 1
                } else if case .zombie = task.state {
                    // Exit is not a context switch charged to the child.
                } else {
                    task.threadUsage.voluntary &+= 1
                    task.processUsage.voluntary &+= 1
                }
            }
        }
        if returning {
            let peersBefore = task.peers
            let forkedBefore = unsafe SystemInfo.accounting.lastPID
            // A sibling may have resolved the same COW fault or replaced
            // the mapping while we waited. Retry through a fresh window.
            if !staleFault {
                switch handleEntry(job.exit, task: &task, aio: &aio, environment: &environment) {
                case .again: break
                case .stop: return
                case .yield: yielded = true; return
                }
            }
            if task.cpu.budget <= 1 || task.stopped || hasRealtime || peersBefore < task.peers ||
               forkedBefore != (unsafe SystemInfo.accounting.lastPID) ||
               task.cpu.affinity & (1 << cpu) == 0 || task.tid != initialThread { return }
            task.cpu.budget -= 1
        }
        for step in 0..<task.process.resources.sliceBudget {
            #if NETWORK
            if step & 7 == 0 && Network.service() { wakeIO() }
            #else
            _ = step
            #endif
            if jails.owners != 0 {
                while let jid = jails.ownerExit() {
                    terminateJail(jid)
                    if task.process.jid == jid { postProcess(9, to: &task.process) }
                }
            }
            // Interrupted calls may have been completed under another
            // task's page table. Delay copyout until this thread is active.
            if !task.retry, let job = task.sending {
                Filesystem.releaseSendFile(job, report: task.frame.x5)
                task.sending = nil
                wakeIO()
            }
            if task.interruptedSleep != 0 {
                let r = task.frame
                let result = SystemInfo.interruptedSleep(r, deadline: task.interruptedSleep)
                task.interruptedSleep = 0
                task.complete(result, r)
            }
            if task.extended.deferredClear && !task.extended.clear() { task.process.signals.post(11) }
            let entry: UInt64?
            if !task.retry && !task.debug.resumeEntry {
                // A blocked syscall can finish through several wake paths.
                // Observe it once here, with its final user return frame.
                if task.debug.executing {
                    task.debug.executing = false
                    if let mask = task.traceMask, mask & 4 != 0 || task.debug.childPID != 0 {
                        traceStop(&task, flags: task.debug.childPID == 0 ? 8 : 0x48)
                        return
                    }
                }
                if task.debug.resumeSignal {
                    task.debug.resumeSignal = false
                    switch task.process.signals.resumeTraced(&task.frame, signal: task.debug.signal) {
                    case .none: break
                    case .caught: task.caughtSignal()
                    case .action(let signal):
                        if SignalState.stops(UInt64(signal)) {
                            task.stop(signal)
                            notifyJobParent(task.process.ppid)
                        } else { finish(&task, signal) }
                        return
                    }
                }
                // FreeBSD installs every deliverable frame before userret.
                // Each frame changes the mask for the next delivery. An
                // unblocked higher signal can therefore run first, while
                // another instance of the same number waits for sigreturn.
                delivery: while true {
                    switch task.process.signals.deliver(&task.frame, traced: task.traced) {
                    case .none: break delivery
                    case .caught: task.caughtSignal()
                    case .action(let signal):
                        if task.traced && signal != 9 {
                            traceStop(&task, flags: 0, signal: signal)
                        } else if SignalState.stops(UInt64(signal)) {
                            task.stop(signal)
                            if task.hasDescriptor { wakeProcessWaiters(Int(task.process.pid) - 1) }
                            notifyJobParent(task.process.ppid)
                        } else {
                            finish(&task, signal)
                        }
                        return
                    }
                }
                if independent {
                    if task.cpu.affinity & (1 << cpu) != 0 && !task.stopped {
                        prepare(&task, slot: activeSlot, cpu: cpu, job: &job)
                    }
                    return
                }
                let before = clock_ticks()
                task.processUsage.system &+= before &- since
                task.threadUsage.system &+= before &- since
                entry = SMP.runSolo(&task.frame)
                since = clock_ticks()
                let elapsed = since &- before
                unsafe SystemInfo.accounting.user(elapsed, on: 0, nice: task.process.resources.nice > 0)
                task.processUsage.user &+= elapsed
                task.threadUsage.user &+= elapsed
            } else {
                // A blocked or traced call resumes on its original CPU.
                // Its arguments were already decoded at the first trap.
                entry = nil
            }
            switch handleEntry(entry, task: &task, aio: &aio, environment: &environment) {
            case .again: continue
            case .stop: return
            case .yield: yielded = true; return
            }
        }
    }

    private enum Outcome { case again, stop, yield }

    // Trap decoding, indirect arguments, fault recovery and tracing all
    // use the same activated VM as the production syscall handler.
    @inline(never)
    private mutating func handleEntry(_ entry: UInt64?, task: inout Task, aio: inout AsyncIO,
                                      environment: inout KernelEnvironment) -> Outcome {
        if let exit = entry {
            let interruptStart = exit == .max ? clock_ticks() : 0
            let trap = Process.trap(&task.frame, esr: exit, isChild: task.process.pid != root + 1)
            switch trap {
            case .syscall: break
            #if ABI_OBSERVE
            case .indirect(let number): trace.indirect(number)
            #endif
            case .preempt:
                unsafe TopMemory.events.interrupts &+= 1
                if task.process.resources.scheduling.kind == .roundRobin { task.realtimeOrder = 0 }
                task.process.resources.sample(task.frame.pc)
                unsafe SystemInfo.accounting.interrupt(clock_ticks() &- interruptStart, on: Int(task.cpu.trapCPU))
                if aio.pending { aio.service(limit: task.process.resources.lockLimit); wakeIO() }
                return .stop
            case .retry:
                unsafe TopMemory.events.traps &+= 1
                unsafe TopMemory.events.faults &+= 1
                task.threadUsage.faults &+= 1
                task.processUsage.faults &+= 1
                // A resolved page fault consumes one step of this slice.
                // Retry the store without rotating the entire run queue.
                return .again
            case .signal(let signal, let code, let address):
                unsafe TopMemory.events.traps &+= 1
                if signal == 5 && code == 2 {
                    // A debugger step is complete. A later PT_CONTINUE
                    // must not inherit TF / SS and stop indefinitely.
                    task.frame.pstate &= ~ChildTrace.stepMask
                }
                #if arch(x86_64)
                let pageFault = exit & 255 == 14
                #else
                let pageFault = exit >> 26 == 0x24 || exit >> 26 == 0x20
                #endif
                if pageFault { unsafe TopMemory.events.faults &+= 1 }
                if task.traced && signal == 5 {
                    // A breakpoint or single-step trap is reported to
                    // the debugger before the child's SIGTRAP action.
                    // The debugger can suppress it or forward it on
                    // PT_CONTINUE, exactly like a queued trace signal.
                    var notice = SignalNotice()
                    notice.code = code
                    task.process.signals.traceNotice = notice
                    traceStop(&task, flags: 0, signal: signal)
                    return .stop
                }
                if let fatal = task.process.signals.fault(&task.frame, signal, code: code, address: address) {
                    finish(&task, fatal)
                    return .stop
                }
                task.caughtSignal()
                return .again
            }
        }
        return dispatchSyscall(&task, aio: &aio, environment: &environment)
    }

    @inline(never)
    private mutating func dispatchSyscall(_ task: inout Task, aio: inout AsyncIO,
                                          environment: inout KernelEnvironment) -> Outcome {
        let cpu = SMP.userCount == 1 ? 0 : smp_cpu_id()
        precondition(cpu == UInt64(task.cpu.trapCPU))
        let retrying = task.retry
        // A blocked syscall can resume several times after one entry.
        if task.debug.resumeEntry {
            task.debug.resumeEntry = false
        } else if !retrying {
            unsafe TopMemory.events.syscalls &+= 1
            if let mask = task.traceMask {
                task.debug.begin(task.frame)
                if mask & 2 != 0 {
                    task.debug.resumeEntry = true
                    traceStop(&task, flags: 4)
                    return .stop
                }
            }
        }
        task.retry = false
        let r = task.frame
        if !retrying && r.x8 < 640 {
            unsafe TopMemory.events.dispatched[Int(cpu)][Int(r.x8)] &+= 1
        }
        #if SINGLE_USER && !MULTIUSER
        let ioStart = clock_ticks()
        defer {
            if cpu != 0 && (r.x8 == 499 || r.x8 == 3 || r.x8 == 4 || r.x8 == 6) {
                intervals[Int(cpu)].ioStart = ioStart
                intervals[Int(cpu)].ioEnd = clock_ticks()
            }
        }
        #endif
        #if ABI_OBSERVE
        if !retrying { trace.enter(r, root: task.process.uid == 0) }
        #endif
        let result: ResultCode
        // Submit returns to user mode first. On the next entry, give
        // aio_cancel and aio_error a chance to observe pending work.
        if aio.pending && r.x8 != 316 && r.x8 != 317 {
            aio.service(limit: task.process.resources.lockLimit)
            wakeIO()
        }
        if task.process.jid != 0 && !Jails.permits(r) {
            // FreeBSD disables global audit administration inside a jail.
            let audit = r.x8 == 445 || r.x8 == 446 || r.x8 == 453
            task.complete(.error(audit ? 78 : 1), r)
            return .again
        }
        // A sleeping operation with a pinned open file already passed
        // the check. Its original descriptor may now refer elsewhere.
        if task.process.fs.capabilityMode || task.process.fs.hasLimits,
           !retrying || (task.sending == nil && task.blockedIO == nil &&
                         task.processWait == nil && task.process.fs.waitingFIFO == nil),
           let denial = task.process.fs.capabilityDenial(r, pid: task.process.pid) {
            #if ABI_OBSERVE
            trace.complete(r.x8, denial)
            #endif
            task.complete(denial, r)
            return .again
        }
        switch r.x8 {
        case 26, 605:
            result = cooperativeTrace(r, task: &task)
        case 515...517, 533...537:
            result = task.process.fs.capabilityCall(r)
        case 338, 436, 506, 507, 508, 597, 598:
            let attachable = !task.traced && task.peers == 0 && task.borrowedVM == nil &&
                task.process.fs.fileGroup == 0 && !aio.pending
            result = jails.call(r, process: &task.process, attachable: attachable)
            if let jid = jails.removing { terminateJail(jid) }
            wakeIO()
        #if RACCT
        case 525...529:
            result = resourceControl(r, task: &task)
        #endif
        case 155:
            result = nfs.call(r, fs: task.process.fs, uid: task.process.uid)
        case 154: // nlm_syscall
            if task.process.uid != 0 { result = .error(1) }
            else {
                #if NETWORK
                let tid = task.tid
                guard let rc = Network.lockService(r, tid: tid, now: clock_ticks(), timeout: &task.timeout) else {
                    task.retry = true
                    task.state = .io(nil)
                    return .stop
                }
                task.timeout = nil
                result = rc
                #else
                result = .error(22) // no local rpcbind or status monitor
                #endif
            }
        case 576: // rpctls_syscall requires an outstanding kernel TLS upcall.
            // Never interpret a caller's cookie as a pointer or a descriptor.
            result = .error(1)
        case 445, 446, 453:
            result = trail.call(r, process: task.process)
        case 45, 335:
            let tid = task.tid
            result = task.userTrace.call(r, process: task.process, tid: tid, name: task.threadName)
        case 51: result = accounting.configure(r.x0, fs: task.process.fs, uid: task.process.uid)
        case 393: // sendfile
            let before = task.sending?.sent ?? 0
            guard let reply = task.process.fs.sendFile(r, pending: &task.sending) else {
                if task.sending?.sent != before { wakeIO() }
                task.state = .io(nil)
                task.retry = true
                return .stop
            }
            result = reply
            wakeIO()
        case 255...257, 314...317, 359, 465, 543, 578, 579:
            let reply = aio.call(r, fs: task.process.fs, deadline: &task.timeout,
                                 limit: task.process.resources.lockLimit, now: clock_ticks(), hz: SystemInfo.frequency)
            if r.x8 == 316 || r.x8 == 317 { aio.service(limit: task.process.resources.lockLimit) }
            guard let reply else {
                task.state = .io(nil)
                task.retry = true
                return .stop
            }
            task.timeout = nil
            wakeIO()
            result = reply
        case 1:
            task.exitValue = UInt32(truncatingIfNeeded: r.x0)
            finish(&task, UInt16(r.x0 & 255) << 8)
            return .stop
        case 2, 66, 251, 518, 600:
            result = fork(&task)
        #if arch(x86_64)
        case 229: // freebsd7_shmctl
            fallthrough
        #endif
        case 228, 230, 231, 512:
            result = sharedMemory.call(r, process: &task.process, views: &task.attachments)
        #if arch(x86_64)
        case 170, 224: // COMPAT_FREEBSD7
            fallthrough
        #endif
        case 225...227, 511:
            switch messages.call(r, pid: task.process.pid, uid: task.process.uid,
                                 groups: task.process.credentials.groups, retry: task.messageWait) {
            case .sleep(let wait):
                task.messageWait = wait
                task.state = .message
                task.retry = true
                return .stop
            case .done(let value): result = value
            case .changed(let value):
                wakeMessages()
                result = value
            }
            task.messageWait = nil
        case 117: result = task.getUsage(r)
        case 589: result = limitUsage(r, current: task)
        case 7, 532:
            guard let status = wait(&task) else {
                task.state = .waiting
                task.retry = true
                return .stop
            }
            result = status
        case 581: result = .value(cpu) // sched_getcpu
        case 484...488, 561, 562: result = cpuSet(r, &task)
        case 584: result = task.barrier.call(r)
        case 519, 520:
            result = descriptorOperation(r, &task)
        case 603, 604:
            if task.process.fs.fileGroup != 0 { publishFiles(task) }
            result = openOrDuplicate(r, &task)
        case 601:
            guard let reply = descriptorWait(r, &task) else {
                task.state = .waiting
                task.retry = true
                return .stop
            }
            if let index = task.processWait {
                Filesystem.releaseProcess(index)
                task.processWait = nil
            }
            result = reply
        case 592: result = task.extended.control(r)
        case 390: result = environment.call(r, uid: task.process.uid)
        case 392: result = uuids.generate(r.x0, count: r.x1 & 0xffff_ffff)
        #if arch(x86_64)
        case 169, 220:
            fallthrough
        #endif
        case 221, 222, 510:
            let reply = Filesystem.systemV { bank in
                bank.call(r, pid: task.process.pid, tid: task.tid, uid: task.process.uid,
                          groups: task.process.credentials.groups, retry: retrying)
            }
            guard let reply else {
                task.state = .sysv(Filesystem.systemV { $0.revision })
                task.retry = true
                return .stop
            }
            result = reply
        case 457...462:
            let tid = task.tid
            var timeoutError: UInt64?
            if retrying {
                if let end = task.timeout, clock_ticks() >= end { timeoutError = 60 }
            } else if (r.x8 == 459 || r.x8 == 460) && r.x4 != 0 {
                // FreeBSD copies the optional absolute CLOCK_REALTIME
                // deadline up front but checks its value only on sleep.
                var sleep = r
                sleep.x8 = 244
                sleep.x0 = 0
                sleep.x1 = 1
                sleep.x2 = r.x4
                let error = SystemInfo.sleepError(sleep) { task.timeout = $0; return 1 }
                if error == 14 { result = .error(error); break }
                if error != 0 { timeoutError = error }
                else if task.timeout == nil { timeoutError = 60 }
            }
            let pid = task.process.pid, uid = task.process.uid
            let outcome = task.process.fs.messageQueue(r, pid: pid, tid: tid, uid: uid,
                                                        retry: retrying, timeoutError: timeoutError)
            switch outcome {
            case .sleep(let version):
                task.state = .mq(version)
                task.retry = true
                return .stop
            case .done(let value): result = value
            case .changed(let value, let notice):
                if let notice { notifyQueue(notice, current: &task) }
                wakeIO()
                result = value
            }
            task.timeout = nil
        case 400...408, 441:
            var deadline: UInt64?
            if r.x8 == 441 && r.x1 != 0 {
                // Validate CLOCK_REALTIME abstime before resolving the
                // descriptor. A ready token wins over an expired timeout.
                var sleep = r
                sleep.x8 = 244
                sleep.x0 = 0
                sleep.x1 = 1
                sleep.x2 = r.x1
                deadline = 0
                let error = SystemInfo.sleepError(sleep) { deadline = $0; return 1 }
                if error != 0 { result = .error(error); break }
            }
            let uid = task.process.uid
            switch task.process.fs.semaphore(r, uid: uid, expired: deadline == 0) {
            case .done(let status): result = status
            case .posted(let i):
                signalSemaphore(i)
                result = .value(0)
            case .block(let i):
                task.state = .semaphore(i)
                task.timeout = deadline
                return .stop
            }
        case 431: // thr_exit, publish the join word before waking libthr
            if r.x0 != 0 && ThreadStart.store(1, at: r.x0) {
                _ = wake(task.process.pid, UserMutex.Key(r.x0), .max)
            }
            for i in 0..<peerBound where threads[i]?.record.pid == task.process.pid {
                _ = SMP.unbind(cpu)
                threads.select(i, in: &task)
                threads.remove(i)
                SMP.bind(cpu, task.execution)
                task.peers -= 1
                trimPeers()
                return .stop
            }
            finish(&task, 0)
            return .stop
        case 432:
            result = ThreadStart.store(SMP.current.tid, at: r.x0) ? .value(0) : .error(14)
        case 464: result = setThreadName(r, &task)
        case 166, 466: result = rtprio(r, &task)
        case 328, 330: result = schedulingQuery(r, task)
        case 430, 455:
            result = startThread(&task)
        case 454:
            // libthr also updates these words from user mode. Serialize
            // the byte-wise read/modify/enqueue with those updates, but
            // let unrelated VMs and pure wake operations run independently.
            let op = r.x1 & 0xffff_ffff
            if op != 3 && op != 16 && op != 21 && SMP.userCount > 1 {
                SMP.waitForReaders(task.execution.vmSlot)
                #if PACKAGES
                if op == 23 || op == 24 { UserSpace.waitForSharedWord(r.x0) }
                #endif
            }
            let pid = task.process.pid, tid = task.tid
            guard let status = task.umtx.call(r, tid: tid, wake: { key, count in
                wake(pid, key, count)
            }) else {
                task.state = .umtx
                task.timeout = task.umtx.deadline
                task.retry = true
                return .stop
            }
            task.timeout = nil
            result = status
        case 442: // thr_suspend
            // Validate the interval before consuming an earlier thr_wake.
            if r.x0 != 0 {
                guard let valid = UserSpace.read(r.x0, 16, {
                    $0.littleWord(at: 0) <= Int64.max && $0.littleWord(at: 8) < 1_000_000_000
                }) else { result = .error(14); break }
                guard valid else { result = .error(22); break }
            }
            if task.wakePending {
                task.wakePending = false
                result = .value(0)
            } else {
                if r.x0 != 0 {
                    var sleep = r
                    sleep.x8 = 240
                    let error = SystemInfo.sleepError(sleep) { task.timeout = $0; return 1 }
                    guard let deadline = task.timeout, deadline > clock_ticks() else {
                        task.timeout = nil
                        task.complete(.error(error == 0 ? 60 : error), r)
                        return .again
                    }
                }
                task.state = .parked
                return .stop
            }
        case 443: result = wakeThread(r.x0, &task)
        case 433, 481: result = signalThread(r, &task)
        case 456 where r.x1 & 0x8000_0000 != 0: // __SIGQUEUE_TID
            let id = Int32(truncatingIfNeeded: r.x0)
            let signal = r.x1 & 0x7fff_ffff
            guard id > 0 && signal <= 128 else { result = .error(22); break }
            let notice = SignalNotice(SignalNotice.queued, from: task.process, value: r.x2)
            result = send(signal, to: UInt64(id), in: &task, from: task.tid, notice: notice)
        case 37, 456: result = kill(r, &task.process)
        case 463:
            let signal = Self.abortSignal(r, pid: task.process.pid)
            finish(&task, signal)
            return .stop
        case 588:
            if task.process.fs.fileGroup != 0 { publishFiles(task) }
            result = compare(r, caller: task.process)
        case 345, 346, 429: // sigtimedwait, sigwaitinfo, sigwait
            guard let outcome = task.process.signals.wait(r, set: &task.waitingSignals,
                                                          deadline: &task.timeout) else {
                task.state = .signalWait
                task.retry = true
                return .stop
            }
            task.waitingSignals = nil
            task.timeout = nil
            // POSIX sigwait returns an error number, including EINTR
            // for libc's cancellation and restart wrapper.
            if r.x8 == 429, case .error(let code) = outcome { result = .value(code) }
            else { result = outcome }
        case 341: // sigsuspend
            if let error = task.process.signals.suspend(r.x0) { result = error }
            else if task.process.signals.ready { result = .error(4) }
            else {
                task.state = .suspended
                return .stop
            }
        case 417, 421...423: // sigreturn, getcontext, setcontext, swapcontext
            if let reply = task.process.signals.context(&task.frame) {
                #if ABI_OBSERVE
                trace.complete(r.x8, reply)
                #endif
                task.complete(reply, r)
            } else if task.traced { task.debug.restoredFrame = true }
            return .again
        #if MAC_BIBA
        case 384, 409:
            let subject = task.process.credentials.groups.biba
            switch MACLabel.copyIn(r.x8 == 384 ? r.x0 : r.x1) {
            case .invalid(let error): result = .error(error)
            case .request(let input):
                let pid = r.x0 & 0xffff_ffff
                if r.x8 == 384 || pid == task.process.pid {
                    result = Biba.output(input, subject.effective, subject.bounds)
                } else if pid > 0, pid <= slots.count, let target = slots[Int(pid - 1)]?.task,
                          task.process.jid == 0 || task.process.jid == target.process.jid {
                    let other = target.process.credentials.groups.biba
                    if case .zombie = target.state { result = .error(3) }
                    else if !other.effective.dominates(subject.effective) { result = .error(3) }
                    else { result = Biba.output(input, other.effective, other.bounds) }
                } else { result = .error(3) }
            }
        case 386...389, 410, 411:
            result = task.process.fs.macVnode(r, uid: task.process.uid)
        case 394: result = MACLabel.invoke(r)
        #else
        case 384, 386...389, 394, 409...411:
            result = MACLabel.call(r, descriptor: { task.process.fs.hasDescriptor($0) }) { pid in
                if pid == task.process.pid { return true }
                guard pid > 0, pid <= slots.count,
                      let target = slots[Int(pid - 1)]?.task else { return false }
                if case .zombie = target.state { return false }
                return true
            }
        #endif
        case 59, 415, 492: // execve, __mac_execve, fexecve
            saveMap(task)
            let slot = task.borrowedVM == nil ? nil : Int(task.process.pid) - 1
            let group = task.process.fs.fileGroup
            if group != 0 { publishFiles(task) }
            if let failure = task.process.exec(&task.frame, freshSlot: slot) {
                // Even a partially built image must leave the borrowed
                // VM intact. libc writes the exec error there before exit.
                if let owner = task.borrowedVM, let slot {
                    UserSpace.activate(owner)
                    UserSpace.resetProcess(slot)
                }
                task.complete(failure, r)
            } else {
                if group != 0 { leaveFiles(task.process.pid, group: group) }
                detachMap(&task)
                #if GRAPHICS && STORAGE && MULTIUSER && !FRAMEBUFFER
                let parent = task.process.ppid
                let login = parent > 0 && parent <= slots.count &&
                    slots[Int(parent - 1)]?.task.process.info.named("login") == true
                if task.process.uid == 0 && login && task.process.info.named("sh") &&
                   task.process.fs.controllingTTY != nil && !task.desktopSession {
                    task.desktopSession = true
                    Display.rootSession(true)
                }
                #endif
                discardThreads(&task)
                #if arch(x86_64)
                task.debug.clearDBRegsOnExec()
                #endif
                _ = SMP.unbind(cpu)
                task.current = task.current.exec(Task.initialTID(task.process.pid))
                SMP.bind(cpu, task.execution)
                task.threadName = nil
                task.wakePending = false
                task.extended = ExtendedError()
                task.enforceOnExec = false
                task.barrier = MemoryBarrier()
                task.process.resources.stopProfiling()
                aio.discard()
                task.execed = true
                terminalEvents(&task)
                wakeIO()
                if let mask = task.traceMask, mask & 5 != 0 {
                    task.debug.executing = false
                    traceStop(&task, flags: 0x18) // PL_FLAG_EXEC | PL_FLAG_SCX
                    return .stop
                }
            }
            return .again
        case 75 where r.x2 & 0xffff_ffff == 10, 544 where r.x2 & 0xffff_ffff == 1:
            result = protect(r, current: &task)
        case 544 where (2...6).contains(r.x2 & 0xffff_ffff): result = reapControl(r, &task)
        case 544 where r.x2 & 0xffff_ffff == 13: result = aslrControl(r, current: &task)
        case 544 where r.x2 & 0xffff_ffff == 14: result = aslrStatus(r, current: task)
        case 544: result = task.procctl(r)
        case 232:
            // Realtime clocks do not consult task CPU usage. Keep their
            // serial fallback out of the process-clock dispatcher as well.
            switch r.x0 & 0xffff_ffff {
            case 0, 9, 10, 13:
                result = SystemInfo.call(r, uid: task.process.uid) ?? .error(78)
            default:
                result = cpuClock(r, current: task) ?? task.process.dispatch(r)
            }
        case 234, 247:
            result = cpuClock(r, current: task) ?? task.process.dispatch(r)
        case 235...239:
            result = task.process.signals.timers.call(r)
            if r.x8 == 236, case .value = result {
                let id = UInt32(truncatingIfNeeded: r.x0)
                if !task.process.signals.updateTimer(id, extra: nil) {
                    _ = updatePeerTimer(task.process.pid, id, extra: nil)
                }
            }
            if task.process.signals.timers.active != 0 { armed |= 1 << (task.process.pid - 1) }
        case 83, 86:
            let hz = SystemInfo.frequency
            switch UInt32(truncatingIfNeeded: r.x0) {
            case 0:
                result = task.alarm.call(r, now: clock_ticks(), hz: hz)
                let bit: UInt64 = 1 << (task.process.pid - 1)
                if task.alarm.deadline != nil || task.process.signals.timers.active != 0 { armed |= bit }
                else { armed &= ~bit }
            case 1: result = task.virtualAlarm.call(r, now: task.processUsage.user, hz: hz)
            case 2:
                let cpu = task.processUsage.user &+ task.processUsage.system
                result = task.profileAlarm.call(r, now: cpu, hz: hz)
            default: result = .error(22)
            }
        case 82, 207, 310:
            result = groupCall(r, &task.process)
        case 165:
            result = Process.sysarch(&task.frame)
        case 202, 570:
            sampleVMTotal(r, current: task)
            if task.process.fs.fileGroup != 0 { publishFiles(task) }
            if let reply = processInfo(r, current: task) { result = reply }
            else if task.process.jid != 0 { result = jails.sysctl(r, jid: task.process.jid) }
            else { result = task.process.dispatch(r) }
        case 560: // kevent, consume changes only on the initial syscall
            let pid = task.process.pid, jid = task.process.jid
            let restricted = task.process.fs.capabilityMode
            if r.x2 != 0 { task.process.signals.kqueueOwner = pid }
            task.process.fs.pipeInterests = Pipes.Interests()
            let check = task.process.fs.kevent(r, wait: &task.eventWait, wakeAt: &task.timeout,
                                               retry: retrying, now: clock_ticks(), hz: SystemInfo.frequency,
                                               owner: pid) { id in
                if restricted { return .restricted }
                if id == pid { return .live }
                guard id > 0, id <= slots.count, let target = slots[Int(id) - 1]?.task,
                      jid == 0 || jid == target.process.jid else { return .missing }
                if case .zombie(let status) = target.state { return .exited(status) }
                return .live
            }
            if !retrying && r.x2 != 0 { wakeIO() }
            guard let check else {
                task.current.record.pipeInterests = task.process.fs.pipeInterests
                task.state = .io(.kevent(console: task.process.fs.pollConsole))
                task.retry = true
                return .stop
            }
            task.timeout = nil
            result = check
        case 93, 209, 522, 545: // select, poll, pselect, ppoll
            let mask = r.x8 == 522 ? r.x5 : r.x8 == 545 ? r.x3 : 0
            if mask != 0 && !retrying {
                if let error = task.process.signals.suspend(mask) {
                    task.complete(error, r)
                    return .again
                }
                if task.process.signals.ready {
                    task.complete(.error(4), r)
                    return .again
                }
            }
            // A timer on a polled kqueue may wake the caller before
            // its own deadline. Keep the original timeout across retries.
            task.process.fs.pollTimer = nil
            if !retrying { task.eventWait.pollEnd = nil }
            task.process.fs.pollConsole = false
            task.process.fs.pipeInterests = Pipes.Interests()
            guard let check = IOWait.scan(r, fs: &task.process.fs, deadline: &task.eventWait.pollEnd,
                                          now: clock_ticks(), hz: SystemInfo.frequency) else {
                task.timeout = task.eventWait.pollEnd
                if let due = task.process.fs.pollTimer { task.timeout = min(task.timeout ?? due, due) }
                task.current.record.pipeInterests = task.process.fs.pipeInterests
                task.state = .io(.select(console: task.process.fs.pollConsole))
                task.retry = true
                return .stop
            }
            if mask != 0 { task.process.signals.resumeMask() }
            if case .error(4) = check { task.process.signals.post(2) }
            task.timeout = nil
            result = check
        #if FFCLOCK
        case 241...243:
            result = feedForward.call(r, uid: task.process.uid)
        #endif
        case 122, 140, 176, 233:
            let previous = SystemInfo.wall
            result = task.process.dispatch(r)
            if !previous.sameMapping(as: SystemInfo.wall) {
                clockChanged(from: previous, step: r.x8 == 122 || r.x8 == 233)
            }
        case 240, 244:
            var deadline: UInt64?
            let error = SystemInfo.sleepError(r) { deadline = $0; return 1 }
            if let deadline {
                task.state = .timer(deadline)
                return .stop
            }
            result = error == 0 || r.x8 == 244 ? .value(error) : .error(error)
        case 321, 331: // yield, sched_yield
            task.realtimeOrder = 0
            let reply = ResultCode.value(0)
            #if ABI_OBSERVE
            trace.complete(r.x8, reply)
            #endif
            reply.apply(to: &task.frame)
            return .yield
        default:
            let transfer: ResultCode
            if let slot = task.blockedIO, let vectors = task.current.record.vectors {
                precondition(r.x8 == 121)
                transfer = Pipes.writev(Filesystem.waitingPipeEndpoint(slot)!, vectors, written: task.pipeWritten)
            } else if let slot = task.blockedIO {
                var request = r
                if task.pipeWritten != 0 {
                    request.x1 += task.pipeWritten
                    request.x2 -= task.pipeWritten
                }
                transfer = task.process.fs.resumeIO(slot, request, uid: task.process.uid, pid: task.process.pid)
            } else {
                transfer = task.process.dispatch(r)
                if r.x8 == 121 {
                    task.current.record.vectors = task.process.fs.pendingVectors
                    task.process.fs.pendingVectors = nil
                }
            }
            // A blocking pipe write may span several ring fills. Keep
            // the original frame and an open-file reference while the
            // reader drains each prefix. Never replay committed bytes.
            let vectorPlan = r.x8 == 121 ? task.current.record.vectors : nil
            if r.x8 == 4 || vectorPlan != nil,
               case .value(let n) = transfer, n != 0,
               n < (vectorPlan?.total ?? r.x2) - task.pipeWritten,
               task.process.fs.waitingOnPipe(r, held: task.blockedIO),
               task.process.fs.waitForIO(r, held: &task.blockedIO, deadline: &task.timeout) {
                task.pipeWritten += n
                wakeIO(task.process.fs.ioChange(r, held: task.blockedIO))
                task.state = .io(.write)
                task.retry = true
                return .stop
            }
            if r.x8 == 50, case .value = transfer {
                // The current slot is out of the table during dispatch.
                for i in 0..<slots.count where slots[i]?.task.process.session == task.process.session {
                    slots[i]?.task.process.loginName = task.process.loginName
                }
            }
            if r.x8 == 416, case .value = transfer, r.x1 != 0, peerBound > 0,
               task.process.signals.ignored(r.x0) {
                for i in 0..<peerBound where threads[i]?.record.pid == task.process.pid {
                    threads[i]?.record.pending.remove(r.x0)
                }
            }
            if Filesystem.takeNotificationWake() { wakeIO() }
            if case .error(35) = transfer,
               task.process.fs.waitForIO(r, held: &task.blockedIO, deadline: &task.timeout) {
                if task.process.fs.waitingOnPipe(r, held: task.blockedIO) {
                    task.state = .io(r.x8 == 3 || r.x8 == 120 ? .read : .write)
                } else {
                    let console = task.blockedIO == nil && task.process.fs.waitingOnConsole(r)
                    task.state = .io(console ? .console : nil)
                }
                task.retry = true
                return .stop
            }
            if vectorPlan != nil { task.current.discardVectors() }
            if task.pipeWritten == 0 {
                result = transfer
            } else {
                // FreeBSD pipe_write suppresses EPIPE after progress,
                // but still reports a bad user address.
                switch transfer {
                case .value(let n): result = .value(task.pipeWritten + n)
                case .error(32), .error(35): result = .value(task.pipeWritten)
                default: result = transfer
                }
                task.pipeWritten = 0
            }
            if case .error(32) = result {
                let noSignal = (r.x8 == 133 && r.x3 & 0x20000 != 0) ||
                               (r.x8 == 28 && r.x2 & 0x20000 != 0) // MSG_NOSIGNAL
                #if NETWORK
                if !noSignal && !task.process.fs.suppressesSignal(r.x0, held: task.blockedIO) { task.process.signals.post(13) }
                #else
                if !noSignal { task.process.signals.post(13) }
                #endif
            }
            if case .error(4) = result, r.x8 == 3 { task.process.signals.post(2) }
            let change: Filesystem.IOChange
            if ThreadHandle.hasWaiters, case .value(let n) = result, n > 0 {
                change = task.process.fs.ioChange(r, held: task.blockedIO)
            } else { change = .rescan }
            if let slot = task.blockedIO {
                Filesystem.releaseIO(slot)
                task.blockedIO = nil
            }
            if retrying { task.timeout = nil }
            switch r.x8 {
            case 54:
                if r.x1 == 0x8004_667e { wakeIO() } // FIONBIO
                if r.x1 == 0x8008_7467 { terminalEvents(&task) }
                if (0x802c_7414...0x802c_7416).contains(r.x1) { wakeIO() }
            case 105:
                let level = r.x1 & 0xffff_ffff, option = r.x2 & 0xffff_ffff
                // SO_RCVBUF can unblock a sender. Clearing TCP_NOPUSH
                // can make a partial segment visible to a reader.
                if case .value = result,
                   (level == 0xffff && option == 0x1002) || (level == 6 && option == 4) { wakeIO() }
            case 4, 121:
                terminalEvents(&task)
                wakeIO(change)
            case 3, 120:
                wakeIO(change)
            case 6, 56, 90, 92, 575:
                terminalEvents(&task)
                wakeIO()
            case 27...30, 98, 131, 133, 134, 471...474, 539, 541, 587: wakeIO()
            default: break
            }
        }
        #if ABI_OBSERVE
        trace.complete(r.x8, result)
        #endif
        #if ABI_GAPS
        if case .error(let code) = result { task.process.info.observe(r.x8, code) }
        #endif
        task.complete(result, r)
        // A hint nominates a descriptor for a private batch. Validate
        // credentials, rights, identity and backing again on each entry.
        if SMP.userCount <= 1 {
            task.cpu.preadHint = nil
        } else {
            #if FULL_BASE
            if r.x8 == 551, case .value = result,
               r.x0 < UInt64(DescriptorCapacity.perProcess) {
                let tagged = r.x0 | SMP.fstatTag
                if task.cpu.preadHint != tagged {
                    task.cpu.preadHint = tagged
                }
            } else if r.x8 == 475, case .value = result,
               r.x0 < UInt64(DescriptorCapacity.perProcess) {
                if task.cpu.preadHint != r.x0 {
                    task.cpu.preadHint = r.x0
                }
            } else if r.x8 == 3,
                      r.x2 > 0 && r.x2 <= 256,
                      case .value(let bytes) = result, bytes > 0,
                      r.x0 < UInt64(DescriptorCapacity.perProcess) {
                let tagged = r.x0 | SMP.sequentialReadTag
                if task.cpu.preadHint != tagged {
                    task.cpu.preadHint = tagged
                }
            } else {
                task.cpu.preadHint = nil
            }
            #else
            if r.x8 == 551, case .value = result,
               r.x0 < UInt64(DescriptorCapacity.perProcess) {
                let tagged = r.x0 | SMP.fstatTag
                if task.cpu.preadHint != tagged {
                    task.cpu.preadHint = tagged
                }
            } else if r.x8 == 475, case .value = result {
                if task.cpu.preadHint != r.x0 {
                    task.cpu.preadHint = r.x0
                }
            } else {
                task.cpu.preadHint = nil
            }
            #endif
        }
        if r.x8 == 327 || r.x8 == 329, case .value = result {
            task.realtimeOrder = 0
            if task.process.resources.scheduling.realtime { hasRealtime = true }
            if hasRealtime { return .stop }
        }
        if task.lendingVM { return .yield }
        // A pipe close can make many reads runnable at once. Finish
        // their deferred copyouts before a short CPU-bound reader
        // consumes its entire slice while every peer is ineligible.
        if retrying && r.x8 == 3 && SMP.userCount > 1 && !hasRealtime {
            for i in 0..<slots.count where slots[i]?.task.retry == true {
                if case .ready = slots[i]?.task.state, slots[i]?.task.frame.x8 == 3,
                   slots[i]?.task.stopped == false { return .stop }
            }
        }
        return .again
    }

    // Only pay for the real-time scan while at least one such thread
    // exists. A rank wins over every lower priority, including timeshare.
    // Equal ranks keep FIFO order across syscall budgets and preemption.
    // Yield, blocking and an RR timer tick return a thread to the tail.
    private var hasRealtime = false
    private var nextOrder: UInt64 = 0
    private var roundRobinTicket: UInt64 = 0
    private var roundRobinStart: UInt64 = 0
    private mutating func realtime(_ now: UInt64, _ earliest: inout UInt64?,
                                   _ inputReady: inout Bool?) -> Int? {
        var bestRank = UInt8.max
        var oldest = UInt64.max
        var chosen: Int?
        var peer: Int?
        var order = nextOrder
        func consider(_ rank: UInt8, _ ticket: inout UInt64, slot: Int, other: Int?) {
            if ticket == 0 {
                order &+= 1
                ticket = order
            }
            if rank < bestRank || (rank == bestRank && ticket < oldest) {
                bestRank = rank
                oldest = ticket
                chosen = slot
                peer = other
            }
        }
        hasRealtime = false
        for i in 0..<slots.count where slots[i]?.task.process.resources.scheduling.realtime == true {
            if case .zombie = slots[i]?.task.state { continue }
            hasRealtime = true
            guard !slots[i]!.task.stopped, !slots[i]!.task.lendingVM else { continue }
            let entry = slots[i]!
            entry.task.withThread { Self.expire(&$0, now, &earliest, &inputReady) }
            let selected = entry.task.current
            if case .ready = selected.record.state {
                let rank = selected.record.priority.rank
                consider(rank, &selected.record.realtimeOrder, slot: i, other: nil)
            } else {
                selected.record.realtimeOrder = 0
            }
        }
        // next() already expired the parked peers, even in sleeping processes.
        for j in 0..<peerBound where threads[j]?.record.priority.realtime == true {
            hasRealtime = true
            let i = Int(threads[j]!.record.pid) - 1
            guard slots[i]?.task.stopped == false, slots[i]?.task.lendingVM == false else { continue }
            if case .ready = threads[j]!.record.state {
                let rank = threads[j]!.record.priority.rank
                consider(rank, &threads[j]!.record.realtimeOrder, slot: i, other: j)
            } else {
                threads[j]!.record.realtimeOrder = 0
            }
        }
        nextOrder = order
        if let i = chosen {
            if let j = peer {
                threads.select(j, in: &slots[i]!.task)
            }
            if roundRobinTicket != oldest {
                roundRobinTicket = oldest
                roundRobinStart = now
            }
        }
        return chosen
    }

    // The directory writer protects the process directory, wait conditions and run queues.
    // Per-CPU translation leases expire before a CPU requests the directory writer again.
    private var ready = ReadyQueues()
    private var busy: UInt8 = 0
    private var sleeping: UInt8 = 0
    private var stopping = false
    private var idleDeadline: UInt64 = 0

    private mutating func wakeCPUs(_ mask: UInt8) {
        var pending = sleeping & mask
        sleeping &= ~pending
        while pending != 0 {
            let cpu = pending.trailingZeroBitCount
            pending &= pending - 1
            smp_kick(UInt64(cpu))
        }
    }

    private mutating func enqueue(_ handle: ThreadHandle, process: Int, resumed: Bool) {
        let priority = handle.record.priority
        if priority.realtime { hasRealtime = true }
        if handle.record.cpu.running { return }
        guard case .ready = handle.record.state else {
            handle.record.cpu.readyOrder = 0
            handle.record.realtimeOrder = 0
            return
        }
        // A FIFO thread keeps its place across system calls and timer
        // traps. RR also rotates after a syscall-heavy 10 ms quantum.
        if priority.realtime {
            if handle.record.realtimeOrder == 0 {
                nextOrder &+= 1
                handle.record.realtimeOrder = nextOrder
                handle.record.cpu.rrStarted = 0
            }
            handle.record.cpu.readyOrder = handle.record.realtimeOrder
        } else if handle.record.cpu.readyOrder == 0 {
            nextOrder &+= 1
            handle.record.cpu.readyOrder = nextOrder
        }
        let mask = resumed || handle.record.retry ? UInt8(1) << handle.record.cpu.trapCPU :
            handle.record.cpu.affinity
        ready.enqueue(process: process, thread: handle.identity.slot, mask: mask,
                      last: handle.record.cpu.last, rank: priority.realtime ? priority.rank : 255,
                      order: handle.record.cpu.readyOrder)
    }

    // A sibling can become the selected handle while this thread is in
    // user mode. Find the original stable cell, never a cached peer index.
    private mutating func select(_ slot: Int, thread: Int) {
        if slots[slot]!.task.current.identity.slot == thread { return }
        for i in 0..<peerBound where threads[i]?.identity.slot == thread {
            threads.select(i, in: &slots[slot]!.task)
            return
        }
        preconditionFailure()
    }

    private mutating func pick(cpu: Int, now: UInt64, earliest: inout UInt64?, inputReady: inout Bool?) -> Int {
        ready.reset(busy: busy)
        hasRealtime = false
        for slot in 0..<slots.count {
            guard let entry = slots[slot], !entry.task.stopped, !entry.task.lendingVM else { continue }
            if case .zombie = entry.task.state { continue }
            entry.task.withThread { Self.expire(&$0, now, &earliest, &inputReady) }
            if !entry.task.debug.suspended {
                enqueue(entry.task.current, process: slot, resumed: entry.task.debug.resumeEntry)
            }
        }
        for i in 0..<peerBound {
            guard let thread = threads[i] else { continue }
            let slot = Int(thread.record.pid) - 1
            guard slots[slot]?.task.stopped == false, slots[slot]?.task.lendingVM == false else { continue }
            enqueue(thread, process: slot, resumed: false)
        }
        let item = ready.candidate(on: cpu)
        wakeCPUs(ready.targets & ~(1 << cpu))
        guard let item else {
            // CPU 0 maintains device polling and timer deadlines even if
            // all runnable threads are pinned to other CPUs.
            if cpu == 0 {
                idleDeadline = min(earliest ?? .max, now &+ max(1, SystemInfo.frequency / 1000))
                smp_prepare_idle(UInt64(busy | ready.targets))
            }
            sleeping |= 1 << cpu
            return -1
        }
        select(item.process, thread: item.thread)
        let entry = slots[item.process]!
        if entry.task.current.record.priority.kind == .roundRobin &&
            entry.task.current.record.cpu.rrStarted == 0 {
            entry.task.current.record.cpu.rrStarted = now
        }
        entry.task.current.record.cpu.readyOrder = 0
        entry.task.current.record.cpu.budget = entry.task.process.resources.sliceBudget
        return item.process
    }

    // These pointers exist for exactly one scheduler lifetime. The ticket
    // owner has exclusive access. Concurrent calls may only read through
    // the directory grant. All CPUs join before the borrow scopes end.
    @unsafe private struct Runtime {
        let scheduler: UnsafeMutablePointer<Scheduler>
        let queues: UnsafeMutablePointer<ProcessSlots<AsyncIO>>
        let environment: UnsafeMutablePointer<KernelEnvironment>
    }

    // This is a live lookup under a shared grant. The thread executing this
    // trap may no longer be the selected thread in the process slot.
    private static func liveEntry(_ address: UInt64, identity: SMP.Identity, vm: Int) -> Directory.Entry? {
        let runtime = unsafe UnsafePointer<Runtime>(bitPattern: UInt(address))!.pointee
        guard let entry = unsafe runtime.scheduler.pointee.slots[vm],
              entry.generation == identity.process, !entry.task.traced,
              !entry.task.stopped, !entry.task.lendingVM, entry.task.borrowedVM == nil,
              entry.task.process.jid == 0, !(unsafe runtime.queues.pointee[vm].pending)
        else { return nil }
        return entry
    }

    static func privateFault(_ runtime: UInt64, identity: SMP.Identity, vm: Int, cpu: Int,
                             address: UInt64) -> UInt64? {
        guard SMP.borrowDirectory() else { return nil }
        defer { SMP.returnDirectory() }
        guard liveEntry(runtime, identity: identity, vm: vm) != nil,
              SMP.activeCPUs(vm) == 1 << cpu, UserSpace.privateFault(vm, address) else { return nil }
        return SMP.changedPrivateVM(vm)
    }

    static func concurrentIO(_ address: UInt64, identity: SMP.Identity, vm: Int, cpu: Int,
                             frame: UserFrame, version: inout UInt64) -> ResultCode? {
        guard SMP.borrowDirectory() else { return nil }
        defer { SMP.returnDirectory() }
        guard let entry = liveEntry(address, identity: identity, vm: vm) else { return nil }
        if entry.task.process.fs.capabilityMode || entry.task.process.fs.hasLimits,
           entry.task.process.fs.capabilityDenial(frame, pid: entry.task.process.pid) != nil { return nil }
        if frame.x8 == 477 || frame.x8 == 73 || frame.x8 == 74 {
            // The reader grant freezes admission. No sibling can enter the
            // VM until after both aliases and the generation are published.
            guard SMP.activeCPUs(vm) == 1 << cpu,
                  let result = entry.task.process.privateMapping(vm, frame) else { return nil }
            version = SMP.changedPrivateVM(vm)
            return .value(result)
        }
        guard !ThreadHandle.observesRegularFile() else { return nil }
        #if NATIVE_DISK && !MAC_BIBA
        if let result = entry.task.process.fs.concurrentNative(frame, cpu: cpu, vm: vm) { return result }
        #endif
        if frame.x8 == 95 || frame.x8 == 550 { return nil }
        return entry.task.process.fs.concurrentIO(frame, cpu: cpu, vm: vm,
                                                   allowChannels: !ThreadHandle.hasWaiters).map { .value($0) }
    }

    private mutating func parallel(_ queues: inout ProcessSlots<AsyncIO>,
                                   _ environment: inout KernelEnvironment) {
        busy = 0
        sleeping = 0
        stopping = false
        withUnsafeMutablePointer(to: &self) { scheduler in
            withUnsafeMutablePointer(to: &queues) { bank in
                withUnsafeMutablePointer(to: &environment) { env in
                    var runtime = unsafe Runtime(scheduler: scheduler, queues: bank, environment: env)
                    withUnsafePointer(to: &runtime) { pointer in
                        let address = UInt64(UInt(bitPattern: pointer))
                        for cpu in 1..<SMP.userCount {
                            smp_submit(cpu, { a, id, _, _ in Scheduler.cpuLoop(a, id) }, address, cpu, 0, 0)
                        }
                        SMP.releaseKernel()
                        _ = Scheduler.cpuLoop(address, 0)
                        SMP.requireUnlocked()
                        for cpu in 1..<SMP.userCount { precondition(smp_join(cpu) == cpu) }
                        SMP.acquireKernel()
                    }
                }
            }
        }
    }

    private enum Action {
        case run, retry, idle(UInt64), stop
    }

    @inline(never)
    private static func cpuLoop(_ address: UInt64, _ cpu: UInt64) -> UInt64 {
        precondition(cpu == smp_cpu_id())
        let runtime = unsafe UnsafePointer<Runtime>(bitPattern: UInt(address))!.pointee
        var job = SMP.Job()
        var idleStart: UInt64?
        while true {
            // Charge idle time on the next acquisition. Requesting another turn just
            // to account for the sleep would queue us twice per wake.
            let waiting = idleStart ?? clock_ticks()
            idleStart = nil
            SMP.enterScheduler()
            let start = clock_ticks()
            if cpu == 0 { unsafe SystemInfo.accounting.idle(start &- waiting) }
            let interrupts = unsafe SystemInfo.accounting.interruptTicks(on: Int(cpu))
            let action = unsafe runtime.scheduler.pointee.turn(cpu, job: &job, queues: &runtime.queues.pointee,
                                                              environment: &runtime.environment.pointee)
            if cpu != 0 {
                let intr = unsafe SystemInfo.accounting.interruptTicks(on: Int(cpu)) &- interrupts
                unsafe SystemInfo.accounting.system(clock_ticks() &- start &- intr, on: Int(cpu))
            }
            if case .run = action {
                // Keep the verified translation root from dispatch installed.
                // The lease pins its tables until this CPU leaves user mode.
                SMP.releaseDirectory()
            } else { SMP.releaseKernel() }
            switch action {
            case .stop: return cpu
            case .run:
                job.runtime = address
                SMP.execute(&job, on: cpu)
            case .retry: continue
            case .idle(let deadline):
                if cpu == 0 {
                    let before = clock_ticks()
                    idleStart = before
                    if before < deadline { _ = clock_wait(deadline) }
                } else { smp_park(cpu) }
            }
        }
    }

    #if SINGLE_USER && !MULTIUSER
    private struct Interval {
        var pid: UInt64 = 0
        var start: UInt64 = 0
        var end: UInt64 = 0
        var ioStart: UInt64 = 0
        var ioEnd: UInt64 = 0
    }
    private var intervals = InlineArray<4, Interval>(repeating: Interval())
    private var observedParallel = false
    private var observedProcesses = false
    private var observedDispatch = false
    private var observedIO = false

    private mutating func observe(_ job: borrowing SMP.Job, on cpu: Int) {
        if !observedIO && (unsafe SMP.overlapped) {
            observedIO = true
            Console.write("\nSMP concurrent mutable file I/O\n")
        }
        let start = job.entered, stop = job.trapped, pid = job.pid
        for i in 0..<4 where i != cpu {
            let previous = intervals[i]
            if start < previous.end && previous.start < stop {
                if !observedParallel && pid == previous.pid {
                    observedParallel = true
                    Console.write("\nSMP parallel user threads\n")
                }
                if !observedProcesses && pid != previous.pid {
                    observedProcesses = true
                    Console.write("\nSMP parallel user processes\n")
                }
            }
            if cpu == 0 && !observedDispatch &&
                start < previous.ioStart && previous.ioEnd < stop {
                observedDispatch = true
                Console.write("\nSMP independent file dispatch\n")
            }
        }
        intervals[cpu].pid = pid
        intervals[cpu].start = start
        intervals[cpu].end = stop
    }
    #endif

    @inline(never)
    private mutating func turn(_ cpu: UInt64, job: inout SMP.Job, queues: inout ProcessSlots<AsyncIO>,
                               environment: inout KernelEnvironment) -> Action {
        let core = Int(cpu)
        busy &= ~(1 << cpu)
        sleeping &= ~(1 << cpu)
        if stopping { return .stop }
        let active: Int
        if let owner = job.identity {
            active = Int(job.pid - 1)
            // Exit and exec can retire a sibling after its lease was
            // acknowledged but before its frame reached the dispatcher.
            guard let entry = slots[active], entry.task.current.identity.process == owner.process,
                  ThreadHandle.isLive(owner) else {
                job.identity = nil
                return .retry
            }
            select(active, thread: owner.slot)
            #if SINGLE_USER && !MULTIUSER
            observe(job, on: core)
            #endif
        } else {
            active = next(after: root, cpu: core)
            if active < 0 { return .idle(idleDeadline) }
        }
        UserSpace.activate(slots[active]!.task.borrowedVM ?? active)
        Directory.dispatch(&self, active, cpu: cpu, job: &job, aio: &queues[active], environment: &environment)
        if let owner = job.identity {
            job.translationRoot = UserSpace.returnRoot(job.vmSlot, cpu: cpu)
            SMP.reserveUser(core, owner, vm: job.vmSlot)
            busy |= 1 << cpu
            return .run
        }
        if case .zombie = slots[active]!.task.state, active == root {
            stopping = true
            wakeCPUs(SMP.userMask)
            return .stop
        }
        afterSlice(active, queues: &queues)
        return .retry
    }

    private mutating func next(after previous: Int, cpu: Int = 0) -> Int {
        while true {
            #if NETWORK
            if Network.service() { wakeIO() }
            #endif
            #if GRAPHICS && FRAMEBUFFER
            if Framebuffer.poll() { wakeIO() }
            #elseif GRAPHICS
            Display.tick()
            #endif
            let uptime = SystemInfo.monotonicTicks
            let frequency = SystemInfo.frequency
            if unsafe SystemInfo.accounting.due(uptime, frequency: frequency) {
                var runnable = 0
                for i in 0..<slots.count where slots[i]?.task.stopped == false {
                    if case .ready = slots[i]?.task.state { runnable += 1 }
                }
                for j in 0..<peerBound {
                    if let peer = threads[j]?.record, case .ready = peer.state,
                       slots[Int(peer.pid) - 1]?.task.stopped == false { runnable += 1 }
                }
                unsafe SystemInfo.accounting.update(uptime, frequency: frequency, runnable: runnable)
            }
            let now = clock_ticks()
            var earliest: UInt64?
            var pending = armed
            while pending != 0 {
                let i = pending.trailingZeroBitCount
                let bit: UInt64 = 1 << i
                pending &= ~bit
                if slots[i]?.task.alarm.expire(now) == true { post(14, to: i) }
                var ids = slots[i]?.task.process.signals.timers.active ?? 0
                while ids != 0 {
                    let id = ids.trailingZeroBitCount
                    ids &= ids - 1
                    if let event = slots[i]?.task.process.signals.timers.expire(id, ticks: now, earliest: &earliest) {
                        postTimer(event, to: i)
                    }
                }
                if let due = slots[i]?.task.alarm.deadline { earliest = min(earliest ?? due, due) }
                else if slots[i]?.task.process.signals.timers.active == 0 { armed &= ~bit }
            }
            if Pipes.takePeerClose() { wakeIO() }
            // Ignored and blocked signals may make a queue readable
            // without interrupting its owner's kevent or poll.
            if Kqueue.takeSignalWake() { wakeIO() }
            // A ready check does not consume UART input. Share its result
            // across all sleepers until the next scan or user-mode entry.
            var inputReady: Bool?
            if peerBound > 0 {
                for j in 0..<peerBound where threads[j] != nil {
                    Self.expire(&threads[j]!.record, now, &earliest, &inputReady)
                }
            }
            if SMP.userCount > 1 {
                return pick(cpu: cpu, now: now, earliest: &earliest, inputReady: &inputReady)
            }
            if hasRealtime {
                // A system call cancels the one-shot hardware timer. A
                // syscall-heavy RR thread must still rotate after 10 ms.
                if slots[previous]?.task.process.resources.scheduling.kind == .roundRobin,
                   slots[previous]?.task.realtimeOrder == roundRobinTicket,
                   now &- roundRobinStart >= SystemInfo.frequency / 100 {
                    slots[previous]?.task.realtimeOrder = 0
                }
                if let i = realtime(now, &earliest, &inputReady) { return i }
            }
            for distance in 1...slots.count {
                let i = (previous + distance) % slots.count
                guard let state = slots[i]?.task.state, slots[i]?.task.stopped == false,
                      slots[i]?.task.lendingVM == false else { continue }
                if case .zombie = state { continue }
                // Keep the common non-threaded path free of register copies.
                if slots[i]!.task.peers == 0 {
                    if slots[i]!.task.debug.suspended { continue }
                    switch state {
                    case .ready: return i
                    case .io(let reason):
                        if Self.ioReady(now, slots[i]!.task.timeout, &earliest, &inputReady, reason) {
                            slots[i]!.task.state = .ready
                            return i
                        }
                        continue
                    case .waiting, .suspended, .message: continue
                    case .timer(let due):
                        if due > now {
                            earliest = min(earliest ?? due, due)
                            continue
                        }
                    case .umtx, .parked, .semaphore, .signalWait:
                        guard let due = slots[i]!.task.timeout else { continue }
                        if due > now {
                            earliest = min(earliest ?? due, due)
                            continue
                        }
                    default: break
                    }
                }
                slots[i]!.task.withThread { Self.expire(&$0, now, &earliest, &inputReady) }
                if slots[i]!.task.peers != 0 {
                    let cursor = slots[i]!.task.cursor < peerBound ? slots[i]!.task.cursor : 0
                    for offset in 0..<peerBound {
                        var j = cursor + offset
                        if j >= peerBound { j -= peerBound }
                        if threads[j]?.record.pid == UInt64(i + 1), case .ready = threads[j]?.record.state {
                            threads.select(j, in: &slots[i]!.task)
                            slots[i]!.task.cursor = (j + 1) % threads.count
                            break
                        }
                    }
                }
                if case .ready = slots[i]!.task.state { return i }
            }
            // The UART is polled. Bound input latency while a timer is pending.
            let pendingIO = inputReady != nil
            if pendingIO && earliest == nil {
                // Bound polling even when every task waits indefinitely.
                // No timed wait should be failed for this optional idle.
                let start = clock_ticks()
                _ = SMP.idle(until: now &+ max(1, SystemInfo.frequency / 1000))
                unsafe SystemInfo.accounting.idle(clock_ticks() &- start)
                continue
            }
            if let deadline = earliest {
                // Also bound each cooperative TSC wait on machines without
                // a usable APIC. Recheck the original deadline on every wake.
                let slice = SystemInfo.frequency / (pendingIO ? 1000 : 2)
                let until = now + min(deadline - now, slice)
                let start = clock_ticks()
                let woke = SMP.idle(until: until)
                unsafe SystemInfo.accounting.idle(clock_ticks() &- start)
                if woke == 0 {
                    for j in 0..<peerBound where threads[j] != nil {
                        Self.clockFailure(&threads[j]!.record)
                    }
                    for i in 0..<slots.count where slots[i] != nil {
                        slots[i]!.task.withThread(Self.clockFailure)
                    }
                }
            }
        }
    }

    mutating func run(_ process: Process, pc: UInt64, stack: UInt64,
                      environment: inout KernelEnvironment) -> UInt64 {
        #if STORAGE
        Directory.run(&self, process: process, pc: pc, stack: stack, environment: &environment)
        #else
        VolatilePayload.pin {
            Directory.run(&self, process: process, pc: pc, stack: stack, environment: &environment)
        }
        #endif
    }

    private mutating func dispatch(_ process: Process, pc: UInt64, stack: UInt64,
                                   environment: inout KernelEnvironment) -> UInt64 {
        defer {
            for j in 0..<peerBound where threads[j] != nil { threads.remove(j) }
            peerBound = 0
            for i in 0..<slots.count where slots[i] != nil { slots.reap(i) }
            trail.close()
            accounting.close()
            jails.shutdown()
        }
        // Timers, procctl and process descriptors each use a bit per PID.
        precondition(slots.count <= UInt64.bitWidth && UInt64(slots.count) + 100000 < nextID)
        root = Int(process.pid) - 1
        unsafe SystemInfo.accounting.lastPID = process.pid
        var active = root
        // One queue per process, shared by its threads. Keep these outside
        // Task so fork never copies file references or inherits completions.
        var queues = ProcessSlots<AsyncIO>(repeating: AsyncIO())
        slots.install(Task(process: process, frame: Process.entry(pc: pc, stack: stack)), at: active)
        slots[active]?.task.isReaper = true
        slots[active]?.task.subtree = process.pid
        if SMP.userCount > 1 {
            Pipes.pin { parallel(&queues, &environment) }
        } else {
            var job = SMP.Job()
            while true {
                UserSpace.activate(slots[active]!.task.borrowedVM ?? active)
                Directory.dispatch(&self, active, cpu: 0, job: &job, aio: &queues[active],
                                   environment: &environment)
                if active == root, case .zombie = slots[active]!.task.state { break }
                afterSlice(active, queues: &queues)
                active = next(after: active)
            }
        }
        active = root
        guard case .zombie(let status) = slots[root]!.task.state else { preconditionFailure() }
        queues[root].discard()
        for i in 0..<peerBound {
            threads[i]?.discardVectors()
            if let slot = threads[i]?.record.blockedIO { Filesystem.releaseIO(slot) }
        }
        for i in 0..<slots.count where i != active && slots[i] != nil {
            slots[i]?.task.current.discardVectors()
            if let slot = slots[i]?.task.blockedIO { Filesystem.releaseIO(slot) }
            queues[i].discard()
            slots[i]?.task.userTrace.close()
            // Release a shared table only at its last live member.
            let sharing = slots[i]!.task.process.fs.fileGroup >> i > 1
            slots[i]?.task.process.fs.onExit(sharing: sharing)
            UserSpace.destroy(i)
        }
        sharedMemory.shutdown()
        let signal = status & 0x7f
        return signal == 0 ? UInt64(status >> 8) : 128 + UInt64(signal)
    }

    private mutating func afterSlice(_ active: Int, queues: inout ProcessSlots<AsyncIO>) {
        if case .zombie = slots[active]!.task.state { queues[active].discard() }
        #if GRAPHICS && STORAGE && MULTIUSER && !FRAMEBUFFER
        if slots[active]!.task.desktopSession && slots[active]!.task.process.uid != 0 {
            slots[active]!.task.desktopSession = false
            Display.rootSession(false)
        }
        #endif
        if slots[active]!.task.hasDescriptor {
            let exited: Bool
            if case .zombie = slots[active]!.task.state { exited = true } else { exited = false }
            Filesystem.updateProcess(active, uid: slots[active]!.task.process.credentials.realUID,
                                     gid: slots[active]!.task.process.credentials.realGID, exited: exited)
        }
        // CPU timers advance only with this process's charged ticks,
        // across all of its threads. Never arm a wall-clock wakeup for
        // a sleeping process. Post after the slice so a signal
        // can interrupt the syscall that just put the caller to sleep.
        let user = slots[active]!.task.processUsage.user
        let virtual = slots[active]!.task.virtualAlarm.expire(user)
        let profile = slots[active]!.task.profileAlarm.expire(user &+ slots[active]!.task.processUsage.system)
        if virtual { post(26, to: active) } // SIGVTALRM
        if profile { post(27, to: active) } // SIGPROF
        if jails.owners != 0 {
            while let jid = jails.ownerExit() { terminateJail(jid) }
        }
        closeProcesses()
        unsafe TopMemory.events.switches &+= 1
    }
}

extension Scheduler {
    // Rebase absolute wall waits, never relative sleeps or CPU clocks.
    // Recover each target from the prior mapping without dereferencing
    // sleeping threads' address spaces or trusting mutable user buffers.
    private mutating func clockChanged(from old: SystemInfo.WallClock, step: Bool) {
        let now = clock_ticks()
        if step, let prior = old.at(now), let current = SystemInfo.wall.at(now), prior != current {
            Filesystem.clockChanged(from: FileTime(seconds: prior.seconds, nanos: prior.nanos),
                                    to: FileTime(seconds: current.seconds, nanos: current.nanos))
        }
        func rebase(_ deadline: UInt64) -> UInt64 {
            guard deadline > now, let target = old.at(deadline) else { return deadline }
            return SystemInfo.realtimeDeadline(target.seconds, target.nanos) ?? .max
        }
        func adjust(_ t: inout Thread) {
            if case .timer(let end) = t.state, SystemInfo.wallSleep(t.frame) {
                t.state = .timer(rebase(end))
            } else if let end = t.timeout {
                switch t.frame.x8 {
                case 441, 459, 460: t.timeout = rebase(end)
                case 454 where t.umtx.realtime:
                    let deadline = rebase(end)
                    t.timeout = deadline
                    t.umtx.retime(deadline)
                default: break
                }
            }
        }
        for i in 0..<slots.count where slots[i] != nil { slots[i]!.task.withThread(adjust) }
        for i in 0..<peerBound where threads[i] != nil { adjust(&threads[i]!.record) }
        wakeIO() // recompute timerfd read, poll, select and kevent waits
    }

    private mutating func openOrDuplicate(_ r: UserFrame, _ task: inout Task) -> ResultCode {
        let pid: UInt64
        let opening = r.x8 == 603
        let flags = r.x1 & 0xffff_ffff
        if opening {
            guard flags & ~11 == 0 else { return .error(22) }
            pid = r.x0 & 0xffff_ffff
            if task.process.fs.capabilityMode {
                // FreeBSD p_canopen permits the caller's direct child.
                // kern_pdopenpid masks lookup and permission failures.
                guard pid > 0, pid <= slots.count, let child = slots[Int(pid) - 1]?.task,
                      child.process.ppid == task.process.pid,
                      child.process.jid == task.process.jid,
                      task.process.credentials.canDebug(child.process.credentials) else { return .error(94) }
                if case .zombie = child.state { return .error(94) }
            }
        } else {
            guard r.x2 & 0xffff_ffff == 0 else { return .error(22) }
            let result = task.process.fs.processID(r.x0, forWait: true)
            guard case .value(let target) = result else { return result }
            pid = target
        }
        guard pid > 0, pid <= slots.count else { return .error(3) }
        let i = Int(pid) - 1
        let remote = Int(Int32(truncatingIfNeeded: r.x1))
        let ids: Credentials
        if pid == task.process.pid {
            if !opening {
                let source = task.process.fs.transferable(remote)
                return task.process.fs.importDescriptor(source)
            }
            ids = task.process.credentials
        } else {
            guard let target = slots[i]?.task else { return .error(3) }
            if !opening, case .zombie = target.state { return .error(3) }
            // Recheck the current target credentials on every pddupfd.
            guard task.process.credentials.canDebug(target.process.credentials) else { return .error(1) }
            if case .zombie = target.state { return .error(16) }
            if !opening {
                return task.process.fs.importDescriptor(target.process.fs.transferable(remote))
            }
            ids = target.process.credentials
        }
        let result = task.process.fs.installProcess(i, uid: ids.realUID, gid: ids.realGID, flags: flags)
        if case .value = result {
            if pid == task.process.pid { task.hasDescriptor = true }
            else { slots[i]?.task.hasDescriptor = true }
        }
        return result
    }

    // The owning thread may have moved between the process slot and the
    // suspended peer pool since the notification was queued.
    private mutating func updatePeerTimer(_ pid: UInt64, _ id: UInt32, extra: UInt64?) -> Bool {
        guard peerBound > 0 else { return false }
        for j in 0..<peerBound where threads[j]?.record.pid == pid {
            if threads[j]?.record.pending.updateTimer(id, extra: extra) == true { return true }
        }
        return false
    }

    private mutating func postTimer(_ event: PosixTimers.Event, to i: Int) {
        guard let pid = slots[i]?.task.process.pid else { return }
        if slots[i]?.task.process.signals.updateTimer(event.id, extra: event.count) == true { return }
        if updatePeerTimer(pid, event.id, extra: event.count) { return }
        let signal = UInt64(event.signal)
        let notice = SignalNotice(timer: event.id, value: event.value, count: event.count)
        if let tid = event.target {
            // Resolve the exact recipient first. A stale thread ID must
            // disarm the timer without waking a stopped process.
            var peer: Int?
            if slots[i]?.task.tid != UInt64(tid) {
                for j in 0..<peerBound where threads[j]?.record.pid == pid && threads[j]?.record.tid == UInt64(tid) {
                    peer = j
                    break
                }
                guard peer != nil else {
                    slots[i]?.task.process.signals.timers.disarm(event.id)
                    return
                }
            }
            if resumeJob(signal, i) {
                if slots[i]?.task.hasDescriptor == true { wakeProcessWaiters(i) }
                notifyJobParent(slots[i]!.task.process.ppid)
            }
            if let peer {
                _ = Self.postPeer(signal, to: &threads[peer]!.record, using: &slots[i]!.task.process.signals, notice: notice)
            } else {
                let entry = slots[i]!
                entry.task.process.signals.post(signal, notice: notice)
                entry.task.notifySelected()
            }
        } else if sendToSlot(signal, i, notice: notice) == true {
            notifyJobParent(slots[i]!.task.process.ppid)
        }
    }

    // FreeBSD encodes process clocks as 0xc0000000 | pid and LWP clocks
    // as 0x80000000 | tid. Only peers of the calling process are visible.
    private func cpuClock(_ r: UserFrame, current: borrowing Task) -> ResultCode? {
        let id = r.x0 & 0xffff_ffff
        if r.x8 == 247 {
            let clock: UInt64
            switch r.x1 & 0xffff_ffff {
            case 0:
                let pid = id == 0 ? current.process.pid : id
                if pid != current.process.pid {
                    guard pid <= slots.count, slots[Int(pid) - 1] != nil else { return .error(3) }
                }
                clock = 0xc000_0000 | pid
            case 1:
                clock = 0x8000_0000 | (id == 0 ? current.tid : id)
            default: return .error(22)
            }
            return UserSpace.write(r.x2, 4) { $0.put(0, clock, width: 4) } ? .value(0) : .error(14)
        }
        guard id == 1 || id == 2 || id == 14 || id == 15 || id >= 0x8000_0000 else { return nil }
        let hz = SystemInfo.frequency
        guard (1000...16_000_000_000).contains(hz) else { return .error(5) }
        let time: FileTime
        if r.x8 == 234 {
            if r.x1 == 0 { return .value(0) }
            time = FileTime(nanos: id <= 2 ? 1_000_000 : 1_000_000_000 / hz + 1)
        } else {
            let key = id & 0x3fff_ffff
            let use: ResourceUsage
            if id <= 2 || id == 15 { use = current.processUsage }
            else if id == 14 { use = current.threadUsage }
            else if id & 0x4000_0000 != 0 {
                if key == current.process.pid { use = current.processUsage }
                else {
                    guard key > 0, key <= slots.count, let other = slots[Int(key) - 1]?.task else { return .error(22) }
                    use = other.processUsage
                }
            } else if key == current.tid { use = current.threadUsage }
            else {
                var peer: ResourceUsage?
                for i in 0..<peerBound where threads[i]?.record.pid == current.process.pid && threads[i]?.record.tid == key {
                    peer = threads[i]?.record.threadUsage
                }
                guard let peer else { return .error(22) }
                use = peer
            }
            let ticks = id == 1 ? use.user : use.user &+ use.system
            let fraction = (ticks % hz) * 1_000_000_000 / hz
            time = FileTime(seconds: ticks / hz, nanos: id <= 2 ? fraction / 1000 * 1000 : fraction)
        }
        return UserSpace.write(r.x1, 16) { time.store(&$0, at: 0) } ? .value(0) : .error(14)
    }

    private mutating func discardThreads(_ task: inout Task) {
        guard task.peers > 0 else { return }
        for i in 0..<peerBound where threads[i]?.record.pid == task.process.pid {
            if let t = threads[i]?.record, t.retry && (t.frame.x8 == 459 || t.frame.x8 == 460) {
                Filesystem.cancelMQ(t.tid)
            }
            #if NETWORK
            if let t = threads[i]?.record, t.retry && t.frame.x8 == 154 { Network.stopLockService(t.tid) }
            #endif
            if let tid = threads[i]?.record.tid { Filesystem.systemV { $0.cancel(tid) } }
            if let job = threads[i]?.record.sending { Filesystem.releaseSendFile(job) }
            if let slot = threads[i]?.record.blockedIO { Filesystem.releaseIO(slot) }
            if let slot = threads[i]?.record.waitingFIFO { Filesystem.cancelFIFO(slot) }
            if let index = threads[i]?.record.processWait { Filesystem.releaseProcess(index) }
            if case .semaphore(let index) = threads[i]?.record.state {
                Filesystem.finishSemaphoreWait(index, acquired: false)
            }
            threads.remove(i)
        }
        trimPeers()
        task.peers = 0
    }

    private static func ioReady(_ now: UInt64, _ deadline: UInt64?, _ earliest: inout UInt64?,
                                _ inputReady: inout Bool?, _ reason: ProcessInfo.IOWaitReason?) -> Bool {
        // Keep periodic device servicing for network and graphics. Only
        // explicit UART waiters may retry for queued terminal input, or a
        // real-time waiter can starve the task that would unblock it.
        if reason?.watchesConsole == true {
            if inputReady == nil { inputReady = TerminalDevice.ready() != 0 }
            if inputReady == true { return true }
        }
        guard let deadline else { return false }
        if deadline <= now { return true }
        earliest = min(earliest ?? deadline, deadline)
        return false
    }

    private static func expire(_ thread: inout Thread, _ now: UInt64, _ earliest: inout UInt64?,
                               _ inputReady: inout Bool?) {
        let deadline: UInt64
        switch thread.state {
        case .mq(let version):
            if PosixMQ.access({ $0.revision }) != version { thread.state = .ready; return }
            guard let end = thread.timeout else { return }
            deadline = end
        case .sysv(let version):
            if Filesystem.systemV({ $0.revision }) != version { thread.state = .ready }
            return
        case .io(let reason):
            if ioReady(now, thread.timeout, &earliest, &inputReady, reason) { thread.state = .ready }
            return
        case .timer(let end): deadline = end
        case .umtx, .parked, .semaphore, .signalWait:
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
        case .semaphore:
            interrupt(&thread, errno: 60)
            return
        case .umtx:
            thread.umtx.interrupt(60)
            thread.timeout = nil
        case .parked:
            thread.extended.deferredClear = true
            ResultCode.error(60).apply(to: &thread.frame)
            thread.timeout = nil
        default: break
        }
        thread.state = .ready
    }

    // A failed hardware wait must release all finite waits, including
    // parked peers. Untimed waits still require their normal wake event.
    private static func clockFailure(_ thread: inout Thread) {
        switch thread.state {
        case .timer: break
        case .io, .umtx, .parked, .semaphore, .signalWait, .mq:
            guard thread.timeout != nil else { return }
            if case .io = thread.state, let mask = thread.saved {
                thread.mask = mask
                thread.saved = nil
            }
        default: return
        }
        interrupt(&thread, errno: 45)
    }

    #if VM_CHECKS
    // Reuse both visible IDs and the physical slot. Old references must
    // remain invalid across exec and across process teardown.
    static func checkThreadOwnership() -> Bool {
        let thread = Thread(pid: 1, tid: 100001, frame: UserFrame(), mask: .init())
        let original = ThreadHandle.allocate(thread)
        let sibling = ThreadHandle.allocate(Thread(pid: 1, tid: 100100, frame: UserFrame(), mask: .init()),
                                            owner: original.identity.process)
        original.record.frame.x0 = 42
        sibling.record.frame.x0 = 73
        let afterExec = original.exec(thread.tid)
        let replaced = !original.live && afterExec.live && sibling.live &&
            afterExec.identity.process == sibling.identity.process &&
            afterExec.record.frame.x0 == 42 && sibling.record.frame.x0 == 73
        afterExec.release()
        sibling.release()
        let again = ThreadHandle.allocate(thread)
        defer { again.release() }
        return replaced && !original.live && !afterExec.live && !sibling.live &&
            again.identity.slot == original.identity.slot &&
            again.identity.process != original.identity.process && again.record.frame.x0 == 0
    }

    // Fault injection without changing the platform clock. Exercise the
    // same transitions for a saved peer and the active register frame.
    static func checkClockFailure(_ zeroWord: UInt64) -> Bool {
        var t = Thread(pid: 1, tid: 100001, frame: UserFrame(), state: .parked, mask: .init())
        clockFailure(&t)
        guard case .parked = t.state else { return false } // no timeout
        t.timeout = 1
        clockFailure(&t)
        guard case .ready = t.state, t.timeout == nil else { return false }
        t.state = .io(nil)
        t.retry = true
        t.timeout = 1
        t.saved = SignalState.Mask(lo: 2)
        clockFailure(&t)
        guard case .ready = t.state, !t.retry, t.mask.lo == 2, t.saved == nil else { return false }
        t.frame.x0 = zeroWord
        t.frame.x1 = 15
        t.frame.x2 = 0
        guard t.umtx.call(t.frame, tid: t.tid, wake: { _, _ in 0 }) == nil else { return false }
        t.state = .umtx
        t.retry = true
        t.timeout = 1
        clockFailure(&t)
        guard case .ready = t.state, t.retry, t.timeout == nil,
              case .error(45) = t.umtx.call(t.frame, tid: t.tid, wake: { _, _ in 0 })
        else { return false }
        return t.umtx.key == nil
    }
    #endif

    private mutating func startThread(_ task: inout Task) -> ResultCode {
        guard !task.traced else { return .error(45) } // only single-thread trace stops
        #if RACCT
        if let limit = task.threadLimit, UInt64(task.peers + 1) >= limit { return .error(67) }
        #endif
        guard nextID < 0x8000_0000 else { return .error(35) }
        for i in 0..<threads.count where threads[i] == nil {
            let id = nextID
            var frame = UserFrame()
            var priority = task.process.resources.scheduling
            let result = ThreadStart.prepare(task.frame, tid: id, uid: task.process.uid, frame: &frame,
                                             scheduling: &priority, timerOnline: task.process.resources.timerOnline)
            guard case .value = result else { return result }
            if priority.realtime { hasRealtime = true }
            nextID += 1
            task.peers += 1
            task.hadThreads = true
            peerBound = max(peerBound, i + 1)
            let peer = Thread(pid: task.process.pid, tid: id, frame: frame, mask: task.process.signals.block,
                              priority: priority, domainPolicy: task.domainPolicy,
                              cpu: SMP.Context(affinity: task.cpu.affinity))
            threads.insert(peer, at: i, owner: task.current.identity.process)
            return .value(0)
        }
        return .error(35)
    }

    // Wait registration and wakeup both hold the directory writer. The active task
    // is never present in the parked peer table.
    private mutating func wake(_ pid: UInt64, _ key: UserMutex.Key, _ count: Int) -> Int {
        var found = 0
        // Each process keeps one thread in its own slot. Include it for
        // process-shared words even when no extra threads are allocated.
        if key.shared {
            for i in 0..<slots.count where i + 1 != pid {
                guard case .umtx = slots[i]?.task.state, slots[i]?.task.umtx.key == key else { continue }
                if found < count {
                    slots[i]?.task.timeout = nil
                    slots[i]?.task.state = .ready
                }
                found += 1
            }
        }
        for i in 0..<peerBound where key.shared || threads[i]?.record.pid == pid {
            guard case .umtx = threads[i]?.record.state, threads[i]?.record.umtx.key == key else { continue }
            if found < count {
                threads[i]?.record.timeout = nil
                threads[i]?.record.state = .ready
            }
            found += 1
        }
        return found
    }

    private mutating func setThreadName(_ r: UserFrame, _ task: inout Task) -> ResultCode {
        // FreeBSD copies first, truncating a long name at MAXCOMLEN. NULL
        // clears the name, distinct from a new thread's inherited p_comm.
        var name = ProcessInfo.Command(repeating: 0)
        if r.x1 != 0 {
            for i in 0..<name.count {
                let (address, overflow) = r.x1.addingReportingOverflow(UInt64(i))
                guard !overflow, let byte = UserSpace.read(address, 1, { $0[0] }) else { return .error(14) }
                if byte == 0 { break }
                if i < name.count - 1 { name[i] = byte }
            }
        }
        let id = r.x0 & 0xffff_ffff
        if id == task.tid { task.threadName = name; return .value(0) }
        for i in 0..<peerBound where threads[i]?.record.tid == id && threads[i]?.record.pid == task.process.pid {
            threads[i]?.record.name = name
            return .value(0)
        }
        return .error(3)
    }

    // FreeBSD p1003_1b.c selects the calling thread for pid 0 and the
    // first live thread for an explicit PID. Our monotonically allocated
    // TIDs preserve creation order even when a peer occupies the main slot.
    private func schedulingQuery(_ r: UserFrame, _ task: Task) -> ResultCode {
        let pid = r.x0 & 0xffff_ffff
        if pid == 0 { return task.process.resources.scheduling.query(r) }
        var tid: UInt64
        var priority: ProcessResources.Priority
        if pid == task.process.pid {
            tid = task.tid
            priority = task.process.resources.scheduling
        } else {
            guard pid <= slots.count, let target = slots[Int(pid) - 1]?.task,
                  task.process.jid == 0 || target.process.jid == task.process.jid else { return .error(3) }
            if case .zombie = target.state { return .error(3) }
            tid = target.tid
            priority = target.process.resources.scheduling
        }
        if tid != Task.initialTID(pid) {
            for i in 0..<peerBound {
                guard let peer = threads[i]?.record, peer.pid == pid, peer.tid < tid else { continue }
                tid = peer.tid
                priority = peer.priority
            }
        }
        return priority.query(r)
    }

    // rtprio(0 PID) and rtprio_thread(0 LWP) both address the caller alone.
    // An explicit PID selects the highest priority on lookup and all LWPs on set.
    private mutating func rtprio(_ r: UserFrame, _ task: inout Task) -> ResultCode {
        let id = r.x1 & 0xffff_ffff
        let all = r.x8 == 166 && id != 0
        var pid = task.process.pid
        var peer: Int?
        if all {
            pid = id
        } else if id != 0 && id != task.tid {
            pid = 0
            for i in 0..<slots.count where slots[i]?.task.tid == id {
                pid = UInt64(i + 1)
                break
            }
            if pid == 0 {
                for i in 0..<peerBound where threads[i]?.record.tid == id {
                    pid = threads[i]!.record.pid
                    peer = i
                    break
                }
            }
        }
        guard pid > 0 && pid <= slots.count else { return .error(3) }
        let index = Int(pid - 1)
        let own = pid == task.process.pid
        if !own {
            guard let state = slots[index]?.task.state else { return .error(3) }
            if case .zombie = state { return .error(3) }
        }
        switch r.x0 & 0xffff_ffff {
        case 0: // RTP_LOOKUP. Processes share a single visibility domain.
            var priority = own ? task.process.resources.scheduling : slots[index]!.task.process.resources.scheduling
            if let peer { priority = threads[peer]!.record.priority }
            if all {
                for i in 0..<peerBound where threads[i]?.record.pid == pid {
                    if threads[i]!.record.priority.rank < priority.rank { priority = threads[i]!.record.priority }
                }
            }
            return UserSpace.write(r.x2, 4) { bytes in
                bytes[0] = priority.kind.rawValue
                bytes[1] = 0
                bytes[2] = priority.value
                bytes[3] = 0
            } ? .value(0) : .error(14)
        case 1:
            let uid = task.process.uid
            if !own && uid != 0 {
                let target = slots[index]!.task.process.credentials.realUID
                guard uid == target || task.process.credentials.realUID == target else { return .error(1) }
            }
            guard let request = UserSpace.read(r.x2, 4, { bytes in
                (UInt16(bytes[0]) | UInt16(bytes[1]) << 8, UInt16(bytes[2]) | UInt16(bytes[3]) << 8)
            }) else { return .error(14) }
            let kind: ProcessResources.Priority.Kind
            switch request.0 {
            case 2, 10, 4:
                guard uid == 0 else { return .error(1) }
                guard request.1 <= 31 else { return .error(22) }
                guard request.0 != 4, task.process.resources.timerOnline else { return .error(45) }
                kind = request.0 == 2 ? .roundRobin : .fifo
                hasRealtime = true
            case 3:
                guard request.1 <= 167 else { return .error(22) }
                kind = .normal
            default: return .error(22)
            }
            let value = ProcessResources.Priority(kind: kind, value: UInt8(request.1))
            if let peer {
                threads[peer]?.record.priority = value
                threads[peer]?.record.realtimeOrder = 0
            } else if own {
                task.process.resources.scheduling = value
                task.realtimeOrder = 0
            } else {
                slots[index]?.task.process.resources.scheduling = value
                slots[index]?.task.realtimeOrder = 0
            }
            if all {
                for i in 0..<peerBound where threads[i]?.record.pid == pid {
                    threads[i]?.record.priority = value
                    threads[i]?.record.realtimeOrder = 0
                }
            }
            return .value(0)
        default: return .error(22)
        }
    }

    private mutating func wakeThread(_ id: UInt64, _ task: inout Task) -> ResultCode {
        if id == task.tid {
            task.wakePending = true
            return .value(0)
        }
        for i in 0..<peerBound where threads[i]?.record.pid == task.process.pid && threads[i]?.record.tid == id {
            if case .parked = threads[i]?.record.state {
                ResultCode.value(0).apply(to: &threads[i]!.record.frame)
                threads[i]?.record.state = .ready
                threads[i]?.record.timeout = nil
            } else {
                threads[i]?.record.wakePending = true
            }
            return .value(0)
        }
        return .error(3)
    }

    // Complete one wait directly on the held object. Its original descriptor
    // may have been closed or replaced by another thread in the same task.
    private mutating func signalSemaphore(_ index: Int) {
        let now = clock_ticks()
        func grant(_ t: inout Thread) -> Bool {
            if let end = t.timeout, end <= now {
                Self.interrupt(&t, errno: 60)
                return false
            }
            Filesystem.finishSemaphoreWait(index, acquired: true)
            ResultCode.value(0).apply(to: &t.frame)
            t.state = .ready
            t.timeout = nil
            return true
        }
        for i in 0..<slots.count {
            if case .semaphore(index) = slots[i]?.task.state, slots[i]!.task.withThread(grant) { return }
        }
        for i in 0..<peerBound {
            if case .semaphore(index) = threads[i]?.record.state, grant(&threads[i]!.record) { return }
        }
    }

    // A signal that races a wakeup must still interrupt a pending retry.
    // UMTX waiter accounting must finish in the owner's address space.
    private static func interrupt(_ thread: inout Thread, errno: UInt64 = 4, restartIO: Bool = false) {
        // Delivery may run in the sender's VM. Preserve the original syscall
        // arguments and deadline until the sleeper can write its own rmtp.
        if errno == 4, case .timer(let deadline) = thread.state {
            thread.interruptedSleep = deadline
            thread.state = .ready
            return
        }
        switch thread.state {
        case .ready where thread.retry, .io, .waiting, .timer, .suspended, .umtx, .parked, .semaphore, .signalWait, .message, .sysv, .mq:
            #if NETWORK
            if thread.retry && thread.frame.x8 == 154 {
                // FreeBSD svc_run exits on a signal. Startup interrupted
                // before registration is not a successful service run.
                let active = Network.stopLockService(thread.tid)
                let rc: ResultCode = active && errno == 4 ? .value(0) : .error(errno)
                rc.apply(to: &thread.frame)
                thread.retry = false
                thread.state = .ready
                thread.timeout = nil
                return
            }
            #endif
            if thread.retry && (thread.frame.x8 == 459 || thread.frame.x8 == 460) {
                Filesystem.cancelMQ(thread.tid)
            }
            if thread.retry && (thread.frame.x8 == 222 || thread.frame.x8 == 169) {
                Filesystem.systemV { $0.cancel(thread.tid) }
            }
            thread.messageWait = nil
            thread.waitingSignals = nil
            if let index = thread.processWait {
                Filesystem.releaseProcess(index)
                thread.processWait = nil
            }
            if let slot = thread.blockedIO {
                thread.vectors?.release()
                thread.vectors = nil
                Filesystem.releaseIO(slot)
                thread.blockedIO = nil
            }
            if let slot = thread.waitingFIFO {
                // Once both sides opened, the rendezvous succeeded even
                // if its peer closed before this thread was rescheduled.
                if errno == 4, thread.frame.x8 == 5 || thread.frame.x8 == 499 || thread.frame.x8 == 298,
                   Filesystem.fifoConnected(slot) {
                    thread.state = .ready
                    return
                }
                Filesystem.cancelFIFO(slot)
                thread.waitingFIFO = nil
            }
            if case .semaphore(let i) = thread.state {
                Filesystem.finishSemaphoreWait(i, acquired: false)
            }
            if thread.umtx.key != nil {
                thread.umtx.interrupt(errno)
            } else if thread.pipeWritten != 0 {
                // A signal completes a partially written pipe, even when
                // the handler requested SA_RESTART.
                ResultCode.value(thread.pipeWritten).apply(to: &thread.frame)
                thread.pipeWritten = 0
                thread.retry = false
            } else if restartIO, thread.retry, thread.frame.x8 == 3 || thread.frame.x8 == 4 ||
                          thread.frame.x8 == 120 || thread.frame.x8 == 121 {
                // An I/O retry has transferred no bytes. Save the syscall
                // instruction in the signal frame so sigreturn re-enters
                // it with the original arguments after the handler runs.
                #if arch(arm64)
                thread.frame.pc -= 4 // svc
                #else
                thread.frame.pc -= 2 // syscall
                #endif
                thread.retry = false
            } else {
                let direct = thread.frame.x8 == 244 || thread.frame.x8 == 429
                let result: ResultCode = direct ? .value(errno) : .error(errno)
                if case .error = result { thread.extended.deferredClear = true }
                result.apply(to: &thread.frame)
                thread.retry = false
            }
            thread.state = .ready
            thread.timeout = nil
        default: break
        }
    }

    private mutating func signalThread(_ r: UserFrame, _ task: inout Task) -> ResultCode {
        let pid = r.x8 == 481 ? r.x0 & 0xffff_ffff : task.process.pid
        let id = r.x8 == 481 ? r.x1 : r.x0
        let signal = (r.x8 == 481 ? r.x2 : r.x1) & 0xffff_ffff
        guard signal <= 128 else { return .error(22) }
        let notice = SignalNotice(SignalNotice.lwp, from: task.process)
        if pid == task.process.pid {
            return send(signal, to: id, in: &task, from: task.tid, notice: notice)
        }
        guard pid > 0, pid <= slots.count, let uid = slots[Int(pid) - 1]?.task.process.uid else { return .error(3) }
        if case .zombie = slots[Int(pid) - 1]?.task.state { return .error(3) }
        guard task.process.uid == 0 || task.process.uid == uid else { return .error(1) }
        return signalOther(signal, Int(pid) - 1, thread: id, current: &task, notice: notice)
    }

    private mutating func send(_ signal: UInt64, to id: UInt64, in task: inout Task,
                               from caller: UInt64, notice: SignalNotice) -> ResultCode {
        var found = false
        if id == task.tid || (id == .max && caller != task.tid) {
            guard task.process.signals.post(signal, notice: notice) else { return .error(35) }
            if caller != task.tid {
                task.notifySelected()
            }
            found = true
        }
        for i in 0..<peerBound where threads[i]?.record.pid == task.process.pid {
            guard id == .max || id == threads[i]!.record.tid else { continue }
            guard Self.postPeer(signal, to: &threads[i]!.record, using: &task.process.signals, notice: notice)
            else { return .error(35) }
            found = true
        }
        return found ? .value(0) : .error(3)
    }
}

// FreeBSD 15.2 CPU sets. Every valid mask on this uniprocessor is {0}.
// Set IDs are shared across fork, with membership itself keeping a dynamic
// set alive. No allocation or lookup is needed on a context switch.
extension Scheduler {
    private mutating func existingSet(_ id: UInt64, _ activeID: UInt64) -> Bool {
        if id <= 2 || id == activeID { return true }
        for i in 0..<slots.count where slots[i]?.task.setID == id {
            if case .zombie = slots[i]?.task.state { continue }
            return true
        }
        return false
    }

    private mutating func cpuSet(_ r: UserFrame, _ task: inout Task) -> ResultCode {
        let level = r.x0 & 0xffff_ffff
        let which = r.x1 & 0xffff_ffff
        let id = r.x2
        let pid = task.process.pid
        if r.x8 == 484 { // cpuset
            var set: UInt64 = 3
            while existingSet(set, task.setID) { set += 1 }
            guard UserSpace.write(r.x0, 4, { $0.put(0, set, width: 4) }) else { return .error(14) }
            task.setID = set
            return .value(0)
        }
        if r.x8 == 485 { // cpuset_setid, PID selector only
            guard level == 2 else { return .error(22) }
            let set = id & 0xffff_ffff
            guard existingSet(set, task.setID) else { return .error(3) }
            guard set != 2 else { return .error(1) } // kernel set
            if r.x1 == .max || r.x1 == pid {
                task.setID = set
            } else {
                guard r.x1 > 0 && r.x1 <= slots.count else { return .error(3) }
                let i = Int(r.x1 - 1)
                guard let owner = slots[i]?.task.process.uid else { return .error(3) }
                if case .zombie = slots[i]?.task.state { return .error(3) }
                guard task.process.uid == 0 || owner == task.process.uid else { return .error(1) }
                slots[i]?.task.setID = set
            }
            return .value(0)
        }

        guard (1...3).contains(level) else { return .error(22) }
        let domain = r.x8 == 561 || r.x8 == 562
        if domain && !(8...32).contains(r.x3) { return .error(34) }
        if r.x8 == 486 && level == 3 && which != 3 { return .error(22) }
        let thread = which == 1 || (which == 9 && (id == .max || id > 99999))
        var target = pid
        var peer: Int?
        var process: Int?
        var set = task.setID
        var policy = task.domainPolicy
        if which == 3 {
            if id != .max { set = id }
            guard existingSet(set, task.setID) else { return .error(3) }
        } else if thread {
            if id != .max && id != task.tid {
                if peerBound > 0 {
                    for i in 0..<peerBound where threads[i]?.record.tid == id && threads[i]?.record.pid == pid {
                        peer = i
                        policy = threads[i]!.record.domainPolicy
                        break
                    }
                }
                guard peer != nil else { return .error(3) }
            }
        } else if which == 2 || which == 9 {
            if id != .max && id != pid {
                guard id > 0 && id <= slots.count else { return .error(3) }
                let i = Int(id - 1)
                guard let owner = slots[i]?.task.process.uid else { return .error(3) }
                if case .zombie = slots[i]?.task.state { return .error(3) }
                guard task.process.uid == 0 || owner == task.process.uid else { return .error(1) }
                process = i
                target = id
                set = slots[i]!.task.setID
                policy = slots[i]!.task.domainPolicy
            }
        } else {
            return .error(22)
        }

        switch r.x8 {
        case 486:
            return UserSpace.write(r.x3, 4) { $0.put(0, level == 1 ? 0 : set, width: 4) }
                ? .value(0) : .error(14)
        case 487, 561:
            var mask = SMP.userMask
            if level == 3 && which != 3 {
                if let peer { mask = threads[peer]!.record.cpu.affinity }
                else if let process { mask = slots[process]!.task.cpu.affinity }
                else { mask = task.cpu.affinity }
                if !thread {
                    for i in 0..<peerBound where threads[i]?.record.pid == target {
                        mask |= threads[i]!.record.cpu.affinity
                    }
                }
            }
            return ProcessResources.copyAffinity(r, policy: level == 3 && which != 3 ? policy : 2,
                                                 mask: mask)
        default:
            guard r.x3 > 0 else { return .error(11) }
            let available: UInt8 = domain ? 1 : SMP.userMask
            guard let mask = UserSpace.read(r.x4, r.x3, { bytes -> UInt8 in
                for i in 1..<bytes.count where bytes[i] != 0 { return 255 }
                return bytes[0]
            }) else { return .error(14) }
            let requested = UInt32(truncatingIfNeeded: r.x5)
            if domain && !(1...4).contains(requested) { return .error(22) }
            if mask == 0 { return .error(11) }
            guard mask & ~available == 0 else { return .error(22) }
            if level != 3 || which == 3 {
                guard level != 1 && set != 0 && task.process.uid == 0 else { return .error(1) }
                // Changing the base set's NUMA policy needs propagation
                // through the full set hierarchy.
                return domain || mask != available ? .error(45) : .value(0)
            }
            if !domain {
                if let peer { threads[peer]?.record.cpu.affinity = mask }
                else if let process { slots[process]?.task.cpu.affinity = mask }
                else { task.cpu.affinity = mask }
                if !thread {
                    for i in 0..<peerBound where threads[i]?.record.pid == target {
                        threads[i]?.record.cpu.affinity = mask
                    }
                }
            } else {
                if let peer { threads[peer]?.record.domainPolicy = requested }
                else if let process { slots[process]?.task.domainPolicy = requested }
                else { task.domainPolicy = requested }
                if !thread && peerBound != 0 {
                    for i in 0..<peerBound where threads[i]?.record.pid == target {
                        threads[i]?.record.domainPolicy = requested
                    }
                }
            }
            return .value(0)
        }
    }
}

// FreeBSD process descriptors. A live open description pins the scheduler
// slot, including after waitpid, so a stale fd can never target a reused PID.
extension Scheduler {
    private mutating func descriptorOperation(_ r: UserFrame, _ task: inout Task) -> ResultCode {
        let signal = r.x1 & 0xffff_ffff
        if r.x8 == 519 && signal > 128 { return .error(22) }
        let result = task.process.fs.processID(r.x0)
        guard case .value(let pid) = result else { return result }
        if r.x8 == 520 {
            return UserSpace.write(r.x1, 4) { $0.put(0, pid, width: 4) } ? .value(0) : .error(14)
        }
        if pid == task.process.pid {
            if signal != 0 { postProcess(signal, to: &task.process) }
            return .value(0)
        }
        let index = Int(pid) - 1
        guard let target = slots[index]?.task, target.hasDescriptor else { return .error(3) }
        let caller = task.process.credentials
        let ids = target.process.credentials
        #if MAC_BIBA
        if let code = caller.groups.biba.signalError(ids.groups.biba) { return .error(code) }
        #endif
        guard task.process.uid == 0 || task.process.uid == ids.realUID || task.process.uid == ids.savedUID ||
              caller.realUID == ids.realUID || caller.realUID == ids.savedUID ||
              (signal == 19 && task.process.session == target.process.session) else { return .error(1) }
        if signal == 0 { return .value(0) }
        if case .zombie = target.state { return .value(0) }
        guard let changed = sendToSlot(signal, index) else { return .error(35) }
        if changed && target.waitByPID {
            if target.process.ppid == task.process.pid {
                if task.process.signals.wantsJobEvents { postProcess(20, to: &task.process) }
            } else { notifyJobParent(target.process.ppid) }
        }
        return .value(0)
    }

    private mutating func descriptorWait(_ r: UserFrame, _ task: inout Task) -> ResultCode? {
        // pdwait uses wait6's option validation and result structures but
        // has no PID selector. Success returns zero, including repeat reads.
        var frame = r
        frame.x8 = 532
        frame.x0 = 0
        frame.x1 = 1
        frame.x2 = r.x1
        frame.x3 = r.x2
        frame.x4 = r.x3
        frame.x5 = r.x4
        guard let request = WaitRequest(frame, group: task.process.group) else { return .error(22) }
        let index: Int
        if let held = task.processWait {
            index = held.index
        } else {
            let result = task.process.fs.processID(r.x0, forWait: true)
            guard case .value(let pid) = result else { return result }
            index = Int(pid) - 1
        }
        if let target = slots[index]?.task {
            let code: UInt16
            let exited: Bool
            var total = target.usage
            if case .zombie(let value) = target.state {
                guard request.options & 16 != 0 else { return .error(3) }
                code = value
                exited = true
                total.add(target.children)
            } else if let value = target.jobEvent,
                      request.options & target.waitEventMask != 0,
                      !target.traced || target.debug.owner == task.process.pid {
                code = value
                exited = false
                if request.options & 8 == 0 { slots[index]?.task.jobEvent = nil }
            } else {
                return Self.sleepForProcess(index, request.options, &task)
            }
            let reply = request.report(target.process, code: code, exited: exited,
                                       exitValue: target.exitValue, total: total, children: target.children,
                                       trapped: target.traced && target.stopped)
            if case .error = reply { return reply }
            return .value(0)
        }
        // A descriptor can be returned to its own process via SCM_RIGHTS.
        guard index + 1 == task.process.pid else { return .error(3) }
        return Self.sleepForProcess(index, request.options, &task)
    }

    private static func sleepForProcess(_ index: Int, _ options: UInt32, _ task: inout Task) -> ResultCode? {
        guard options & 1 == 0 else { return .error(35) }
        if task.processWait == nil {
            guard let held = task.process.fs.retainProcess(task.frame.x0, index: index) else {
                return .error(9)
            }
            task.processWait = held
        }
        return nil
    }

    private mutating func wakeProcessWaiters(_ index: Int) {
        for i in 0..<slots.count where slots[i]?.task.processWait?.index == index { slots[i]?.task.state = .ready }
        if peerBound > 0 {
            for i in 0..<peerBound {
                guard let handle = threads[i], let wait = handle.record.processWait else { continue }
                if wait.index == index { handle.record.state = .ready }
            }
        }
    }

    private mutating func closeProcesses() {
        while let event = Filesystem.takeProcessClose() {
            let i = event.index
            guard slots[i]?.task.hasDescriptor == true else { continue }
            if !event.last {
                if event.kill, case .zombie = slots[i]?.task.state { continue }
                if event.kill { _ = sendToSlot(9, i) }
                continue
            }
            slots[i]?.task.hasDescriptor = false
            if case .zombie = slots[i]?.task.state {
                if slots[i]?.task.waitByPID == false { slots.reap(i) }
                continue
            }
            if slots[i]?.task.waitByPID == false {
                let adopter = slots[i]?.task.reaper ?? UInt64(root + 1)
                reparent(i, to: adopter)
                slots[i]?.task.waitByPID = true
            }
            if event.kill { _ = sendToSlot(9, i) }
        }
    }
}

#if RACCT
extension Scheduler {
    // Directory hides the running task from scans. Read and update
    // process rules here so fork, exec, exit and PID reuse stay serialized.
    private mutating func resourceControl(_ r: UserFrame, task: inout Task) -> ResultCode {
        guard task.process.uid == 0 && task.process.jid == 0 else { return .error(1) }
        guard r.x1 > 0 else { return .error(22) }
        guard r.x1 <= 4096 else { return .error(7) }
        guard let filter = UserSpace.string(r.x0, limit: r.x1, tooLong: ResourceFilter(error: 63),
                                           { ResourceFilter.parse($0) }) else { return .error(14) }
        if let e = filter.error { return .error(e) }
        if (r.x8 == 526 || r.x8 == 527) && r.x3 > 16 * 1024 * 1024 { return .error(7) }

        var reply = ResourceReply()
        if let pid = filter.pid {
            guard pid > 0 && pid <= UInt64(slots.count) else { return .error(3) }
            let i = Int(pid) - 1
            if pid == task.process.pid {
                return Self.resourceAction(r, filter: filter, target: &task, reply: &reply)
            }
            guard slots[i] != nil else { return .error(3) }
            if case .zombie = slots[i]?.task.state { return .error(3) }
            return Self.resourceAction(r, filter: filter, target: &slots[i]!.task, reply: &reply)
        }

        // A subjectless query enumerates every matching rule. Restrict
        // wildcard removal to explicitly selected processes for now.
        guard r.x8 == 526 else { return .error(r.x8 == 529 ? 45 : 22) }
        for i in 0..<slots.count {
            let pid = UInt64(i + 1)
            if case .zombie = slots[i]?.task.state { continue }
            let limit = pid == task.process.pid ? task.threadLimit : slots[i]?.task.threadLimit
            if let limit, filter.matches(limit) { reply.rule(pid, limit) }
        }
        return reply.write(r)
    }

    private static func resourceAction(_ r: UserFrame, filter: ResourceFilter, target: inout Task,
                                       reply: inout ResourceReply) -> ResultCode {
        switch r.x8 {
        case 525:
            let hz = SystemInfo.frequency
            guard hz > 0 else { return .error(5) }
            let cpu = (target.processUsage.user &+ target.processUsage.system) / hz
            let wall = (clock_ticks() &- target.started) / hz
            reply.usage(cpu, wall, memory: target.process.memory, threads: target.peers + 1)
        case 526, 527:
            if let limit = target.threadLimit, r.x8 == 527 || filter.matches(limit) {
                reply.rule(target.process.pid, limit)
            }
        case 528:
            guard filter.denyThreads, let amount = filter.amount else { return .error(22) }
            target.threadLimit = amount
            return .value(0)
        case 529:
            guard let limit = target.threadLimit, filter.matches(limit) else { return .error(3) }
            target.threadLimit = nil
            return .value(0)
        default: return .error(78)
        }
        return reply.write(r)
    }
}
#endif

// Cooperative ptrace(2) and pdptrace(2). Only the opted-in child's parent
// can trace the child and its followed descendants. External attach and
// arbitrary signal injection still need separate lifecycle support.
extension Scheduler {
    // SwiftBSD currently loads PIE and the runtime linker at fixed bases.
    // Accept disabling ASLR for an opted-in debugger and track FreeBSD's
    // inherited policy bit. Never claim PROC_ASLR_ACTIVE or accept a force
    // enable request until executable mappings are actually randomized.
    private mutating func aslrControl(_ r: UserFrame, current: inout Task) -> ResultCode {
        guard r.x0 & 0xffff_ffff == 0 else { return .error(22) } // P_PID
        guard let policy = UserSpace.read(r.x3, 4, { bytes in
            UInt64(bytes[0]) | UInt64(bytes[1]) << 8 |
            UInt64(bytes[2]) << 16 | UInt64(bytes[3]) << 24
        }) else { return .error(14) }
        guard policy == 2 || policy == 3 else {
            return .error(policy == 1 ? 45 : 22)
        }
        let pid = r.x1 == 0 ? current.process.pid : r.x1
        guard pid > 0, pid <= UInt64(slots.count) else { return .error(3) }
        if pid == current.process.pid {
            current.aslrForce = policy
            return .value(0)
        }
        let index = Int(pid - 1)
        guard let target = slots[index]?.task,
              target.process.jid == current.process.jid else { return .error(3) }
        if case .zombie = target.state { return .error(3) }
        guard current.process.credentials.canDebug(target.process.credentials) else { return .error(1) }
        slots[index]?.task.aslrForce = policy
        return .value(0)
    }

    private func aslrStatus(_ r: UserFrame, current: Task) -> ResultCode {
        guard r.x0 & 0xffff_ffff == 0 else { return .error(22) } // P_PID
        let pid = r.x1 == 0 ? current.process.pid : r.x1
        guard pid > 0 && pid <= UInt64(slots.count) else { return .error(3) }
        var policy = current.aslrForce
        if pid != current.process.pid {
            guard let target = slots[Int(pid - 1)]?.task,
                  target.process.jid == current.process.jid,
                  current.process.credentials.canSee(target.process.credentials)
            else { return .error(3) }
            if case .zombie = target.state { return .error(3) }
            policy = target.aslrForce
        }
        return UserSpace.write(r.x3, 4) { $0.put(0, policy, width: 4) } ? .value(0) : .error(14)
    }

    private mutating func traceStop(_ task: inout Task, flags: UInt64, signal: UInt16 = 5,
                                    signalEvent: Bool = true) {
        task.debug.flags = flags
        task.debug.signal = flags == 0 ? UInt64(signal) : 0
        task.debug.hasSignalEvent = signalEvent
        task.stop(signal)
        if task.hasDescriptor { wakeProcessWaiters(Int(task.process.pid) - 1) }
        notifyJobParent(task.debug.owner)
    }

    private mutating func cooperativeTrace(_ r: UserFrame, task: inout Task) -> ResultCode {
        let request = r.x0 & 0xffff_ffff
        let descriptor = r.x8 == 605
        if request == 0 { // PT_TRACE_ME always names the caller
            guard !task.traced else { return .error(16) }
            let parent = task.process.ppid
            guard parent > UInt64(root + 1), parent <= UInt64(slots.count),
                  let owner = slots[Int(parent - 1)]?.task, owner.process.jid == task.process.jid,
                  owner.process.credentials.canDebug(task.process.credentials) else { return .error(1) }
            guard task.peers == 0, task.borrowedVM == nil, task.waitByPID else { return .error(45) }
            task.debug.owner = parent
            task.traceMask = 1 // PTRACE_DEFAULT = PTRACE_EXEC
            return .value(0)
        }

        let pid: UInt64
        if descriptor {
            // Check the actual descriptor every time, including dup and SCM_RIGHTS.
            // The descriptor pins the process slot even after PID-based reaping.
            guard let rights = task.process.fs.capability(r.x1) else { return .error(9) }
            guard rights.allows(0, 1 << 24) else { return .error(93) }
            let lookup = task.process.fs.processID(r.x1, forWait: true)
            guard case .value(let number) = lookup else { return lookup }
            pid = number
        } else {
            let id = r.x1 & 0xffff_ffff
            if id > 100000 && id <= 100000 + UInt64(slots.count) {
                pid = id - 100000
                guard slots[Int(pid - 1)]?.task.tid == id else { return .error(3) }
            } else { pid = id }
        }
        if pid == task.process.pid { return .error(request == 10 ? 22 : 1) }
        guard pid > 0, pid <= UInt64(slots.count) else { return .error(3) }
        let index = Int(pid - 1)
        guard let child = slots[index]?.task, child.process.jid == task.process.jid,
              !descriptor || child.hasDescriptor else { return .error(3) }
        if case .zombie = child.state { return .error(3) }
        let lwp = r.x2 & 0xffff_ffff
        if descriptor && lwp != 0xffff_ffff && lwp != child.tid { return .error(3) }
        guard task.process.credentials.canSee(child.process.credentials) else { return .error(3) }
        guard task.process.credentials.canDebug(child.process.credentials) else { return .error(1) }
        if request == 10 { // PT_ATTACH: give a live sole-LWP process a trace stop.
            guard !child.traced else { return .error(16) }
            // A shared or borrowed address space cannot be stopped in
            // isolation by this scheduler. Keep that limitation explicit.
            guard child.peers == 0, child.borrowedVM == nil, child.waitByPID
            else { return .error(45) }
            // FreeBSD rejects tracing an ancestor from an already-traced
            // process, which would make a debugger/tracee wait cycle.
            if task.traced {
                var ancestor = task.process.ppid
                for _ in 0..<slots.count {
                    if ancestor == pid { return .error(22) }
                    guard ancestor > 0, ancestor <= UInt64(slots.count),
                          let next = slots[Int(ancestor - 1)]?.task else { break }
                    ancestor = next.process.ppid
                }
            }
            var target = child
            target.traceMask = 1 // PTRACE_DEFAULT = PTRACE_EXEC
            target.debug.owner = task.process.pid
            traceStop(&target, flags: 0, signal: 17, signalEvent: false) // PT_ATTACH stop
            slots[index]!.task = target
            return .value(0)
        }
        guard let mask = child.traceMask else { return .error(1) }
        // WNOWAIT leaves jobEvent pending. A plain job stop does not confer
        // any inspection rights, even on a parent with a process descriptor.
        guard child.debug.owner == task.process.pid, child.stopped, child.jobEvent == nil else {
            return .error(16)
        }
        let address = descriptor ? r.x3 : r.x2
        let data = (descriptor ? r.x4 : r.x3) & 0xffff_ffff
        switch request {
        case 1, 2, 4, 5: // PT_READ_I/D and PT_WRITE_I/D: one 32-bit word.
            guard task.process.fs.sameRoot(as: child.process.fs) else { return .error(1) }
            return ChildTrace.transferWord(address, data: data, writing: request == 4 || request == 5,
                                           child: child.borrowedVM ?? index,
                                           parent: task.borrowedVM ?? Int(task.process.pid - 1))
        case 8: // PT_KILL: SIGKILL wins over debugger holds and queued signals.
            slots[index]?.task.process.signals.pending = PendingSignals()
            slots[index]?.task.debug.suspended = false
            guard sendToSlot(9, index) != nil else { return .error(11) }
            return .value(0)
        case 7, 9, 11, 20, 21, 22: // PT_CONTINUE, PT_STEP, PT_DETACH, syscall stops
            guard data <= 128 else { return .error(22) }
            guard request == 9 || request == 11 || address == 1 else { return .error(45) }
            if request == 11 {
                slots[index]?.task.traceMask = nil
                slots[index]?.task.debug.owner = 0
                slots[index]?.task.debug.suspended = false
                slots[index]?.task.debug.resumeSignal = false
                slots[index]?.task.process.signals.traceNotice = nil
            } else if request >= 20 {
                slots[index]?.task.traceMask = mask | (request == 20 ? 2 : request == 21 ? 4 : 6)
            }
            if request == 9 { slots[index]?.task.frame.pstate |= ChildTrace.stepMask }
            if data != 0 && request != 11 {
                // The debugger may replace a stopped signal with any valid
                // signal. Keep its original siginfo only when forwarding
                // the same notification, and synthesize a fresh one for an
                // injected signal or a synthetic attach/exec stop.
                if child.debug.signal != data || child.process.signals.traceNotice == nil {
                    slots[index]?.task.process.signals.traceNotice = SignalNotice()
                }
                slots[index]?.task.debug.signal = data
                slots[index]?.task.debug.resumeSignal = true
            } else { slots[index]?.task.process.signals.traceNotice = nil }
            slots[index]?.task.stopped = false
            // FreeBSD only forwards a nonzero detach signal when there is
            // a real stopped signal notification. PT_ATTACH's synthetic
            // SIGSTOP has none, so PT_DETACH there accepts but drops data.
            if request == 11 && data != 0,
               let previous = child.process.signals.traceNotice {
                let notice = data == child.debug.signal ? previous : SignalNotice()
                guard sendToSlot(data, index, notice: notice) != nil else { return .error(11) }
            }
            return .value(0)
        case 16, 17: // PT_CLEARSTEP, PT_SETSTEP on a stopped LWP.
            if request == 16 { slots[index]?.task.frame.pstate &= ~ChildTrace.stepMask }
            else { slots[index]?.task.frame.pstate |= ChildTrace.stepMask }
            return .value(0)
        case 18, 19: // PT_SUSPEND and PT_RESUME are thread holds, not continues.
            // The current cooperative trace model can represent the sole
            // LWP's hold. Preserve EOPNOTSUPP for multi-LWP targets until
            // each saved Thread carries a separate debugger suspension.
            guard child.peers == 0 else { return .error(45) }
            slots[index]?.task.debug.suspended = request == 18
            return .value(0)
        case 12: // PT_IO
            guard task.process.fs.sameRoot(as: child.process.fs) else { return .error(1) }
            return ChildTrace.transferData(address, child: child.borrowedVM ?? index,
                                       parent: task.borrowedVM ?? Int(task.process.pid - 1))
        case 13: // PT_LWPINFO
            return child.debug.lwpInfo(address, size: data, tid: child.tid,
                                       name: child.threadName ?? child.process.info.name, signals: child.process.signals)
        case 14: // PT_GETNUMLWPS
            return .value(UInt64(child.peers + 1))
        case 15: // PT_GETLWPLIST
            guard data > 0 && data <= Int32.max else { return .error(22) }
            let tid = child.tid
            return UserSpace.write(address, 4) { $0.put(0, tid, width: 4) } ? .value(1) : .error(14)
        case 33, 35: // PT_GETREGS and PT_GETFPREGS
            return ChildRegisters.get(request, address: address, frame: child.frame)
        case 34, 36: // PT_SETREGS and PT_SETFPREGS
            guard var changed = slots[index]?.task.frame else { return .error(3) }
            let result = ChildRegisters.set(request, address: address, frame: &changed)
            if case .value = result { slots[index]?.task.frame = changed }
            return result
        #if arch(x86_64)
        case 37: // PT_GETDBREGS: FreeBSD struct dbreg, 16 64-bit slots.
            return child.debug.getDBRegs(address)
        case 38: // PT_SETDBREGS: accept only genuinely unarmed images.
            return slots[index]!.task.debug.setDBRegs(address)
        case 71, 73: // PT_GETFSBASE, PT_GETGSBASE
            let base = request == 71 ? child.frame.tls : child.frame.gsBase
            return UserSpace.write(address, 8) { $0.put(0, base) } ? .value(0) : .error(14)
        case 72, 74: // PT_SETFSBASE, PT_SETGSBASE
            guard let base = UserSpace.read(address, 8, { $0.littleWord(at: 0) })
            else { return .error(14) }
            guard UserSpace.addressRange(base, 1) else { return .error(22) }
            if request == 72 { slots[index]?.task.frame.tls = base }
            else { slots[index]?.task.frame.gsBase = base }
            return .value(0)
        #endif
        case 23, 24: // PT_FOLLOW_FORK, PT_LWP_EVENTS
            let bit: UInt64 = request == 23 ? 8 : 16
            slots[index]?.task.traceMask = data == 0 ? mask & ~bit : mask | bit
            return .value(0)
        case 25: // PT_GET_EVENT_MASK
            guard data == 4 else { return .error(22) }
            return UserSpace.write(address, 4) { $0.put(0, mask, width: 4) } ? .value(0) : .error(14)
        case 26: // PT_SET_EVENT_MASK
            guard data == 4 else { return .error(22) }
            guard let events = UserSpace.read(address, 4, { bytes in
                UInt64(bytes[0]) | UInt64(bytes[1]) << 8 | UInt64(bytes[2]) << 16 | UInt64(bytes[3]) << 24
            }) else { return .error(14) }
            guard events & ~0x3f == 0 else { return .error(22) }
            // Preserve the FreeBSD event mask, including PTRACE_VFORK.
            // vfork's parent-release event requires a separate lifecycle
            // increment; ordinary fork and exec stops remain precise.
            slots[index]?.task.traceMask = events
            return .value(0)
        case 27: return child.debug.arguments(address, size: data)
        case 28: return child.debug.result(address, size: data, frame: child.frame)
        default: return .error(45)
        }
    }
}
