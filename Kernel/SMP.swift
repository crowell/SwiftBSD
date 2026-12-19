#if hasFeature(Embedded)
// Giant serializes kernel mutations. Dispatch owns every submitted
// buffer until join, including on early user exits. APs run with interrupts
// masked in the kernel and have their own exception stacks and user timers.
enum SMP {
    nonisolated(unsafe) private static var online: UInt64 = 1
    nonisolated(unsafe) private static var enabled: UInt64 = 1
    // The BSP publishes each selected CPU's complete record before submit.
    // It does not edit these slots until every submitted worker has joined.
    // A fixed bank keeps the common SMP.Job and runRound frame unchanged.
    nonisolated(unsafe) private static var fstatSlots =
        InlineArray<4, Filesystem.WorkerFstat?>(repeating: nil)
    nonisolated(unsafe) private static var fstatMask: UInt8 = 0

    static func clearWorkerFstats() {
        // Invalidate all previous records without touching their 224-byte
        // payloads on unrelated clock/read rounds.
        unsafe fstatMask = 0
    }

    @inline(never)
    static func prepareWorkerFstat(_ cpu: Int, _ candidate: Filesystem.WorkerFstat?) {
        guard let snapshot = candidate else { return }
        unsafe fstatSlots[cpu] = snapshot
        unsafe fstatMask |= 1 << cpu
    }

    static func workerFstat(_ cpu: UInt64) -> Filesystem.WorkerFstat? {
        guard unsafe fstatMask & (1 << cpu) != 0 else { return nil }
        return unsafe fstatSlots[Int(cpu)]
    }
    // A successful sequential read tags the existing positioned-read hint.
    // Real descriptors are below 768; the tag never reaches a syscall.
    static let sequentialReadTag: UInt64 = 1 << 63
    static let fstatTag: UInt64 = 1 << 62

    static var count: UInt64 { unsafe online }
    static var userCount: UInt64 { unsafe enabled }
    static var userMask: UInt8 { (1 << userCount) - 1 }

    struct Context {
        var affinity = SMP.userMask
        var last: UInt8 = 0
        // Latched at trap return. Scheduling, affinity changes and a wait
        // can all intervene before the syscall finally completes.
        var trapCPU: UInt8 = 0
        // Give a new process a bounded chance to run on another CPU. Once
        // it demonstrates a short syscall loop, keep it on the boot CPU
        // until it spends a measurable interval in user mode again.
        var workerHint = true
        var shortCalls: UInt8 = 0
        var usage = CPUAccounting.Window(at: clock_ticks())
        var pending: UInt64?
        var retryFault = false
        // Two consecutive private monotonic clock calls can enter a bounded
        // CPU0-only batch. An isolated query does not slow the next syscall.
        var clockBurst: UInt8 = 0
        // Last successful AP-eligible file descriptor and operation.
        // The boot CPU revalidates it before each round; this is a hint,
        // never authority to use a stale fd after close, dup or exec.
        var preadHint: UInt64?
    }

    static func start() {
        let n = smp_start()
        guard n > 0 && n <= 4 else { Console.failure("invalid CPU count") }
        initializeCPU(0)
        if n == 1 { return }
        for i in 1..<n { smp_submit(i, probeCPU, i, 0x1254, i + 17, 0xfeed_face) }
        for i in 1..<n where smp_join(i) != i { Console.failure("CPU rendezvous") }
        #if SMP_IDLE_FAULT_TEST && arch(x86_64)
        // A disposable QEMU guest must print the kernel fault and halt.
        // Returning here would mean the unexpected-vector gate was lost.
        Console.write("AP idle fault injection\n")
        smp_submit(1, smp_idle_fault_test, 0, 0, 0, 0)
        _ = smp_join(1)
        Console.failure("AP idle fault returned")
        #else
        unsafe online = n
        Console.write("SMP online=")
        Console.hex(n)
        Console.write("\n")
        #endif
    }

    static func enableUsers(_ timerOnline: Bool) {
        guard count > 1 && timerOnline else { return }
        for cpu in 1..<count {
            smp_submit(cpu, smp_user_init, cpu, 0, 0, 0)
            guard smp_join(cpu) == 1 else { break }
            UserSpace.installKernelStack(cpu)
            smp_submit(cpu, { id, _, _, _ in
                guard id == smp_cpu_id() else { return 0 }
                return smp_stack_remaining(id)
            }, cpu, 0, 0, 0)
            let remaining = smp_join(cpu)
            precondition(remaining > UserSpace.kernelStackBytes - 4096 &&
                         remaining <= UserSpace.kernelStackBytes)
            unsafe enabled = cpu + 1
        }
        Console.write("SMP user CPUs=")
        Console.hex(userCount)
        Console.write("\n")
    }
}

private func probeCPU(_ cpu: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64) -> UInt64 {
    if b != 0x1254 || c != cpu + 17 || d != 0xfeed_face { return 0 }
    SMP.initializeCPU(cpu)
    return smp_cpu_id()
}

extension SMP {
    struct Job {
        var identity: Identity?
        var frame = UserFrame()
        var translationRoot: UInt64 = 0
        var vmSlot: Int = -1
        // Immutable snapshots of process-local values. A worker may answer
        // these calls without touching the boot CPU's scheduler or VM state.
        var pid: UInt64 = 0
        var ppid: UInt64 = 0
        var tid: UInt64 = 0
        var realUID: UInt64 = 0
        var effectiveUID: UInt64 = 0
        var realGID: UInt64 = 0
        var effectiveGID: UInt64 = 0
        // Credentials are process-local and cannot change until all workers
        // return to the boot CPU. sched_getcpu instead reports this worker.
        var setugid: Bool = false
        // Only jobs with an exclusive process VM receive a copyout slot.
        // Sibling threads use ordinary dispatch for pointer syscalls.
        var copyoutSlot: Int = -1
        var stackBytes: UInt64 = 0
        var clockFrequency: UInt64 = 0
        var clockEpochTicks: UInt64 = 0
        // The BSP freezes this mapping for one joined worker round. Guest
        // clock adjustments cannot race a query on another CPU.
        var wallClock: SystemInfo.WallClock?
        var preadDescriptor: UInt64 = .max
        var preadPayload: BaseImage.WorkerPayload?
        #if NATIVE_DISK
        var nativePread: Filesystem.WorkerNativePread?
        var nativeRead: Filesystem.WorkerNativeRead?
        #endif
        #if FULL_BASE && !NATIVE_DISK
        var immutableRead: Filesystem.WorkerImmutableRead?
        #endif
        #if FULL_BASE
        var immutableOffset: Int = 0
        #endif
        var batchTicks: UInt64 = 0
        var start: UInt64 = 0
        var stop: UInt64 = 0
        var ticks: UInt64 = 0
        var systemTicks: UInt64 = 0
        var fastCalls: UInt64 = 0
        var trapCPU: UInt8 = .max
        var exit: UInt64 = 0
        var pageFault: Bool {
            #if arch(x86_64)
            exit & 0xff == 14
            #else
            exit >> 26 == 0x24 || exit >> 26 == 0x20
            #endif
        }
    }

    // Each secondary owns a distinct whole Job until it publishes its
    // return. No thread can enter a syscall while these pointers are live.
    static func run(_ jobs: inout InlineArray<4, Job>, mask: UInt8) {
        // CPU 0 may run another process while the selected thread runs
        // on a secondary. Suspend its dispatch binding for the whole round.
        precondition(mask & ~userMask == 0)
        let dispatcher = unbind(0)
        for cpu in 0..<4 where mask & (1 << cpu) != 0 {
            let slot = jobs[cpu].vmSlot
            if cpu != 0 || slot != dispatcher.vmSlot {
                jobs[cpu].translationRoot = UserSpace.workerRoot(slot, cpu: cpu)
            }
        }
        depart(jobs.span, mask: mask)
        defer {
            resumeKernel(mask)
            bind(0, dispatcher)
        }
        withUnsafeMutableBytes(of: &jobs) { bytes in
            let base = UInt64(UInt(bitPattern: bytes.baseAddress!))
            for i in 1..<userCount where mask & (1 << i) != 0 {
                let address = base + i * UInt64(MemoryLayout<Job>.stride)
                smp_submit(i, runWorker, address, i, 0, 0)
            }
            if mask & 1 != 0 {
                // A primary pinned to a secondary may leave CPU 0
                // available to run an independent process.
                _ = runWorker(base, 0, 0, 0)
            }
            requireUnlocked()
            for i in 1..<userCount where mask & (1 << i) != 0 { _ = smp_join(i) }
        }
    }
}

private protocol SequentialReadMode {
    static var enabled: Bool { get }
}
private enum OrdinaryWorker: SequentialReadMode { static let enabled = false }
#if FULL_BASE
private enum SequentialWorker: SequentialReadMode { static let enabled = true }
#endif

// Select a specialized loop once per joined round. Most jobs have no
// sequential read ticket and pay no extra per-syscall branch.
private func runWorker(_ address: UInt64, _ cpu: UInt64, _ c: UInt64, _ d: UInt64) -> UInt64 {
    #if FULL_BASE
    let job = unsafe UnsafeMutablePointer<SMP.Job>(bitPattern: UInt(address))!
    #if NATIVE_DISK
    if unsafe job.pointee.nativeRead != nil {
        return runWorkerLoop(SequentialWorker.self, address, cpu, c, d)
    }
    #else
    if unsafe job.pointee.immutableRead != nil {
        return runWorkerLoop(SequentialWorker.self, address, cpu, c, d)
    }
    #endif
    #endif
    return runWorkerLoop(OrdinaryWorker.self, address, cpu, c, d)
}

private func runWorkerLoop<Mode: SequentialReadMode>(_ mode: Mode.Type,
                                                    _ address: UInt64, _ cpu: UInt64,
                                                    _ c: UInt64, _ d: UInt64) -> UInt64 {
    let job = unsafe UnsafeMutablePointer<SMP.Job>(bitPattern: UInt(address))!
    let owner = unsafe SMP.Execution(identity: job.pointee.identity!,
                                     pid: job.pointee.pid, tid: job.pointee.tid,
                                     vmSlot: job.pointee.vmSlot,
                                     translationRoot: job.pointee.translationRoot)
    UserSpace.enterWindow(owner.translationRoot, slot: owner.vmSlot, cpu: cpu)
    defer {
        if owner.translationRoot != 0 { precondition(smp_vm_root() == owner.translationRoot) }
        UserSpace.leaveWindow()
    }
    SMP.bind(cpu, owner)
    defer {
        let completed = SMP.unbind(cpu)
        precondition(completed == owner)
    }
    unsafe job.pointee.start = clock_ticks()
    // Identity results and the clock resolution are copied before dispatch.
    // The clock copyout additionally checks immutable user tables and private
    // frames. Other syscalls wait for the join before full dispatch, tracing
    // and signal delivery. The count and time bounds limit a tight loop.
    while true {
        let entered = clock_ticks()
        let retry = unsafe job.pointee.fastCalls != 0
        let exit = unsafe SMP.enterUser(&job.pointee.frame, on: cpu, retry: retry)
        let trapped = clock_ticks()
        unsafe job.pointee.ticks &+= trapped &- entered
        #if arch(x86_64)
        let syscall = exit == 0
        #else
        let syscall = exit >> 26 == 0x15 && exit & 0xffff == 0
        #endif
        // FreeBSD's libc syscall(2) enters with SYS_syscall (0) in the
        // service register and the requested number in the first argument.
        // __syscall(2) uses 198. Direct libc stubs use the requested number
        // in the service register. All three forms are equivalent for these
        // scalar identity calls because none takes a user pointer or args.
        let entry = unsafe job.pointee.frame.x8
        let number = entry == 0 || entry == 198
            ? unsafe job.pointee.frame.x0 : entry
        let fastCalls = unsafe job.pointee.fastCalls
        let budget = unsafe job.pointee.batchTicks
        let withinBudget = trapped &- (unsafe job.pointee.start) < budget
        #if FULL_BASE
        if mode.enabled && syscall && fastCalls < 1023 && withinBudget && number == 3,
           unsafe job.pointee.copyoutSlot >= 0,
           unsafe fastSequentialRead(job, entry, number) { continue }
        #endif
        // Realtime queries can run on the caller's CPU using a complete
        // snapshot of the guest clock mapping. The immutable mapping also
        // includes any active adjtime/NTP rate. An optional gettimeofday
        // timezone output still uses the ordinary serialized ABI path.
        if syscall && fastCalls < 1023 && withinBudget &&
           (number == 116 || number == 232),
           unsafe job.pointee.copyoutSlot >= 0,
           let wall = unsafe job.pointee.wallClock {
            let indirect = entry == 0 || entry == 198
            let id = number == 116 ? UInt64(0) :
                (indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0) & 0xffff_ffff
            let output = number == 116
                ? (indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0)
                : (indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1)
            let timezone = number == 116
                ? (indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1) : 0
            if (id == 0 || id == 9 || id == 10 || id == 13),
               output != 0, timezone == 0, let stamp = wall.at(clock_ticks()),
               UserSpace.workerWriteTimespec(unsafe job.pointee.copyoutSlot,
                                             stackBytes: unsafe job.pointee.stackBytes,
                                             at: output, seconds: stamp.seconds,
                                             nanos: number == 116 ? stamp.nanos / 1000 :
                                                (id == 13 ? 0 : stamp.nanos)) {
                if indirect { unsafe job.pointee.frame.x8 = number }
                unsafe ResultCode.value(0).apply(to: &job.pointee.frame)
                unsafe job.pointee.fastCalls &+= 1
                continue
            }
        }
        // The dispatcher snapshots each descriptor under Giant. An image range or a
        // complete tiny native-file copy is frozen in this Job until every
        // worker joins. Different fds, restricted capabilities, long reads
        // and non-private destinations use ordinary dispatch after the join.
        if syscall && fastCalls < 1023 && withinBudget && number == 475,
           unsafe job.pointee.copyoutSlot >= 0 {
            let indirect = entry == 0 || entry == 198
            let fd = indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0
            let output = indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1
            let count = indirect ? unsafe job.pointee.frame.x3 : unsafe job.pointee.frame.x2
            let position = indirect ? unsafe job.pointee.frame.x4 : unsafe job.pointee.frame.x3
            let descriptor = unsafe job.pointee.preadDescriptor
            if fd == descriptor && count <= 256 && position <= Int.max {
                func copy(_ source: Span<UInt8>) -> Int {
                    let offset = Int(position)
                    let n = min(Int(count), max(0, source.count - offset))
                    if n == 0 { return 0 }
                    return UserSpace.workerWritePrivate(unsafe job.pointee.copyoutSlot,
                                                        stackBytes: unsafe job.pointee.stackBytes,
                                                        at: output,
                                                        from: source.extracting(offset..<(offset + n))) ? n : -1
                }
                var copied: Int?
                if let payload = unsafe job.pointee.preadPayload {
                    copied = BaseImage.workerContents(payload, copy)
                }
                #if NATIVE_DISK
                if copied == nil, let native = unsafe job.pointee.nativePread {
                    copied = copy(native.bytes.span.extracting(0..<native.length))
                }
                #endif
                if let copied, copied >= 0 {
                    if indirect { unsafe job.pointee.frame.x8 = number }
                    unsafe ResultCode.value(UInt64(copied)).apply(to: &job.pointee.frame)
                    unsafe job.pointee.fastCalls &+= 1
                    continue
                }
            }
        }
        // The BSP encoded a complete 224-byte FreeBSD stat while it owned
        // the descriptor table. No mutating syscall can run until this Job
        // joins. A private-page copyout is the only AP-side operation.
        if syscall && fastCalls < 1023 && withinBudget && number == 551,
           unsafe job.pointee.copyoutSlot >= 0,
           let snapshot = SMP.workerFstat(cpu) {
            let indirect = entry == 0 || entry == 198
            let fd = indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0
            let output = indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1
            if fd == UInt64(snapshot.fd) &&
               UserSpace.workerWritePrivate(unsafe job.pointee.copyoutSlot,
                                            stackBytes: unsafe job.pointee.stackBytes,
                                            at: output, from: snapshot.bytes.span) {
                if indirect { unsafe job.pointee.frame.x8 = number }
                unsafe ResultCode.value(0).apply(to: &job.pointee.frame)
                unsafe job.pointee.fastCalls &+= 1
                continue
            }
        }
        // thr_self only copies this thread's immutable ID. The worker may
        // write it when the process owns its VM exclusively and the entire
        // destination is backed by private, already writable pages. Other
        // mappings need ordinary fault and COW handling after the join.
        if syscall && fastCalls < 1023 && withinBudget && number == 432,
           unsafe job.pointee.copyoutSlot >= 0 {
            let output = entry == 0 || entry == 198
                ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0
            let tid = owner.tid
            var bytes = InlineArray<8, UInt8>(repeating: 0)
            for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: tid >> (i * 8)) }
            if UserSpace.workerWritePrivate(unsafe job.pointee.copyoutSlot,
                                            stackBytes: unsafe job.pointee.stackBytes,
                                            at: output, from: bytes.span) {
                if entry == 0 || entry == 198 { unsafe job.pointee.frame.x8 = number }
                unsafe ResultCode.value(0).apply(to: &job.pointee.frame)
                unsafe job.pointee.fastCalls &+= 1
                continue
            }
        }
        if syscall && fastCalls < 1023 && withinBudget && number == 234,
           unsafe job.pointee.copyoutSlot >= 0 {
            let indirect = entry == 0 || entry == 198
            let id = indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0
            let output = indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1
            let hz = unsafe job.pointee.clockFrequency
            if id & 0xffff_ffff == 4 && (1000...16_000_000_000).contains(hz) &&
               (output == 0 || UserSpace.workerWriteTimespec(unsafe job.pointee.copyoutSlot,
                                                              stackBytes: unsafe job.pointee.stackBytes,
                                                              at: output, seconds: 0,
                                                              nanos: 1_000_000_000 / hz + 1)) {
                if indirect { unsafe job.pointee.frame.x8 = number }
                unsafe ResultCode.value(0).apply(to: &job.pointee.frame)
                unsafe job.pointee.fastCalls &+= 1
                continue
            }
        }
        #if arch(arm64)
        // CNTVCT_EL0 is one shared architectural counter on ARM64. The
        // boot tick and frequency are immutable, so a worker can answer a
        // monotonic query without observing mutable wall-clock state.
        if syscall && fastCalls < 1023 && withinBudget && number == 232,
           unsafe job.pointee.copyoutSlot >= 0 {
            let indirect = entry == 0 || entry == 198
            let id = indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0
            let output = indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1
            let hz = unsafe job.pointee.clockFrequency
            let epoch = unsafe job.pointee.clockEpochTicks
            if id & 0xffff_ffff == 4 && output != 0 &&
               (1000...16_000_000_000).contains(hz) {
                let now = clock_ticks()
                if now >= epoch {
                    let elapsed = now - epoch
                    let seconds = elapsed / hz
                    // hz <= 16e9 bounds this product below UInt64.max.
                    let nanos = (elapsed % hz) * 1_000_000_000 / hz
                    if UserSpace.workerWriteTimespec(unsafe job.pointee.copyoutSlot,
                                                     stackBytes: unsafe job.pointee.stackBytes,
                                                     at: output, seconds: seconds,
                                                     nanos: nanos) {
                        if indirect { unsafe job.pointee.frame.x8 = number }
                        unsafe ResultCode.value(0).apply(to: &job.pointee.frame)
                        unsafe job.pointee.fastCalls &+= 1
                        continue
                    }
                }
            }
        }
        #endif
        let value: UInt64?
        switch number {
        case 20: value = owner.pid
        case 39: value = unsafe job.pointee.ppid
        case 24: value = unsafe job.pointee.realUID
        case 25: value = unsafe job.pointee.effectiveUID
        case 43: value = unsafe job.pointee.effectiveGID
        case 47: value = unsafe job.pointee.realGID
        case 253: value = unsafe job.pointee.setugid ? 1 : 0
        case 581: value = cpu
        default: value = nil
        }
        if syscall && fastCalls < 1023 && withinBudget, let value {
            if entry == 0 || entry == 198 {
                unsafe job.pointee.frame.x8 = number
            }
            unsafe ResultCode.value(value).apply(to: &job.pointee.frame)
            unsafe job.pointee.fastCalls &+= 1
            continue
        }
        unsafe job.pointee.exit = exit
        break
    }
    let origin = smp_cpu_id()
    precondition(origin == cpu)
    unsafe job.pointee.trapCPU = UInt8(origin)
    unsafe job.pointee.stop = clock_ticks()
    // This is the time spent in the Swift fast path between user entries.
    // The low-level trap and eret stubs remain inside `ticks`; a precise
    // FreeBSD-style user/system split needs timestamps in those stubs.
    unsafe job.pointee.systemTicks = job.pointee.stop &- job.pointee.start &- job.pointee.ticks
    return cpu
}

#if FULL_BASE && !NATIVE_DISK
@inline(never)
private func fastSequentialRead(_ job: UnsafeMutablePointer<SMP.Job>, _ entry: UInt64,
                                _ number: UInt64) -> Bool {
    guard let ticket = unsafe job.pointee.immutableRead else { return false }
    let indirect = entry == 0 || entry == 198
    let fd = indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0
    let output = indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1
    let count = indirect ? unsafe job.pointee.frame.x3 : unsafe job.pointee.frame.x2
    guard fd == UInt64(ticket.fd), count > 0 && count <= 256 else { return false }
    let offset = unsafe job.pointee.immutableOffset
    guard offset >= 0 else { return false }
    var copied = -1
    if offset >= ticket.payload.count {
        copied = 0
    } else {
        let n = min(Int(count), ticket.payload.count - offset)
        if let ok = BaseImage.workerContents(ticket.payload, { source in
            UserSpace.workerWritePrivate(unsafe job.pointee.copyoutSlot,
                                         stackBytes: unsafe job.pointee.stackBytes,
                                         at: output,
                                         from: source.extracting(offset..<(offset + n)))
        }), ok {
            copied = n
        }
    }
    guard copied >= 0 else { return false }
    unsafe job.pointee.immutableOffset += copied
    if indirect { unsafe job.pointee.frame.x8 = number }
    unsafe ResultCode.value(UInt64(copied)).apply(to: &job.pointee.frame)
    unsafe job.pointee.fastCalls &+= 1
    return true
}
#endif

#if FULL_BASE && NATIVE_DISK
@inline(never)
private func fastSequentialRead(_ job: UnsafeMutablePointer<SMP.Job>, _ entry: UInt64,
                                _ number: UInt64) -> Bool {
    guard let ticket = unsafe job.pointee.nativeRead,
          let payload = unsafe job.pointee.nativePread else { return false }
    let indirect = entry == 0 || entry == 198
    let fd = indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0
    let output = indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1
    let count = indirect ? unsafe job.pointee.frame.x3 : unsafe job.pointee.frame.x2
    guard fd == UInt64(ticket.fd), count > 0 && count <= 256 else { return false }
    let offset = unsafe job.pointee.immutableOffset
    guard offset >= 0 else { return false }
    let copied: Int
    if offset >= payload.length {
        copied = 0
    } else {
        let n = min(Int(count), payload.length - offset)
        guard UserSpace.workerWritePrivate(unsafe job.pointee.copyoutSlot,
                                           stackBytes: unsafe job.pointee.stackBytes,
                                           at: output,
                                           from: payload.bytes.span.extracting(offset..<(offset + n)))
        else { return false }
        copied = n
    }
    unsafe job.pointee.immutableOffset += copied
    if indirect { unsafe job.pointee.frame.x8 = number }
    unsafe ResultCode.value(UInt64(copied)).apply(to: &job.pointee.frame)
    unsafe job.pointee.fastCalls &+= 1
    return true
}
#endif
#endif
