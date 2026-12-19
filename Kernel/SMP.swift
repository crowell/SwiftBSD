#if hasFeature(Embedded)
// CPUs share the process directory for independent file and pipe calls.
// Each CPU owns its user job until it publishes the saved frame.
// Secondary CPUs run with interrupts
// masked in the kernel and have their own exception stacks and user timers.
enum SMP {
    nonisolated(unsafe) private static var online: UInt64 = 1
    nonisolated(unsafe) private static var enabled: UInt64 = 1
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
        // Set in exclusive dispatch before user entry. The owner alone publishes
        // its frame after trapping. Waiters retain their original trap CPU.
        var running = false
        var readyOrder: UInt64 = 0
        var rrStarted: UInt64 = 0
        var budget = 0
        var usage = CPUAccounting.Window(at: clock_ticks())
        // Last successful AP-eligible file descriptor and operation.
        // Dispatch revalidates it before each user entry; this is a hint,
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
    // Keep the shared dispatch set and counter layout together.
    enum LiveCall: UInt64 {
        case read = 3, write = 4, pread = 475, pwrite = 476
        case seek = 478, stat = 551, flags = 92
        case map = 477, unmap = 73, protect = 74
        case sync = 95, dataSync = 550

        var index: Int {
            switch self {
            case .read: 0
            case .write: 1
            case .pread: 2
            case .pwrite: 3
            case .seek: 4
            case .stat: 5
            case .flags: 6
            case .map: 7
            case .unmap: 8
            case .protect: 9
            case .sync: 10
            case .dataSync: 11
            }
        }
        static let calls: InlineArray<12, LiveCall> = [
            .read, .write, .pread, .pwrite, .seek, .stat, .flags, .map, .unmap, .protect, .sync, .dataSync
        ]
    }

    struct Job {
        var identity: Identity?
        var frame = UserFrame()
        var translationRoot: UInt64 = 0
        var vmSlot: Int = -1
        var version: UInt64 = 0
        var ticket: UInt64 = 0
        var stat: Filesystem.WorkerFstat?
        // Immutable snapshots of process-local values. A worker may answer
        // these calls without touching shared scheduler or VM state.
        var pid: UInt64 = 0
        var ppid: UInt64 = 0
        var tid: UInt64 = 0
        var realUID: UInt64 = 0
        var effectiveUID: UInt64 = 0
        var realGID: UInt64 = 0
        var effectiveGID: UInt64 = 0
        // Validate mutable values at the trap. sched_getcpu reports this CPU.
        var setugid: Bool = false
        // Only jobs with an exclusive process VM receive a copyout slot.
        // Sibling threads use ordinary dispatch for pointer syscalls.
        var copyoutSlot: Int = -1
        var stackBytes: UInt64 = 0
        var clockFrequency: UInt64 = 0
        var clockEpochTicks: UInt64 = 0
        // The caller snapshots this mapping before entering user mode. Guest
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
        #if SINGLE_USER && !MULTIUSER
        var entered: UInt64 = 0
        var trapped: UInt64 = 0
        #endif
        var ticks: UInt64 = 0
        var systemTicks: UInt64 = 0
        var runtime: UInt64 = 0
        var privateFaults: UInt64 = 0
        var transfers = InlineArray<12, UInt64>(repeating: 0)
        var ioCalls: UInt64 = 0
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

    // The caller owns this register image until the next scheduling turn.
    // Live descriptor lookups require a new directory grant.
    static func execute(_ job: inout Job, on cpu: UInt64) {
        withUnsafeMutablePointer(to: &job) { pointer in
            _ = runWorker(UInt64(UInt(bitPattern: pointer)), cpu, 0, 0)
        }
        returned(Int(cpu), job.identity!, vm: job.vmSlot)
    }
}

private protocol SequentialReadMode {
    static var enabled: Bool { get }
}
private enum OrdinaryWorker: SequentialReadMode { static let enabled = false }
#if FULL_BASE
private enum SequentialWorker: SequentialReadMode { static let enabled = true }
#endif

// Select a specialized loop once per dispatch. Most jobs have no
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
    // frames. Other syscalls request exclusive access for full dispatch, tracing
    // and signal delivery. The count and time bounds limit a tight loop.
    while true {
        let entered = clock_ticks()
        let retry = unsafe job.pointee.privateFaults != 0 || job.pointee.fastCalls != 0 || job.pointee.ioCalls != 0
        let exit = unsafe SMP.enterUser(&job.pointee.frame, on: cpu, retry: retry)
        let trapped = clock_ticks()
        #if SINGLE_USER && !MULTIUSER
        unsafe job.pointee.entered = entered
        unsafe job.pointee.trapped = trapped
        #endif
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
        let fastCalls = unsafe job.pointee.fastCalls + job.pointee.ioCalls + job.pointee.privateFaults
        let budget = unsafe job.pointee.batchTicks
        // Check after the trap, before copying any bytes. A later
        // writer can overlap the copy of the CPU-private result. Native
        // file bytes have a separate epoch because shared directory
        // grants can now write the disk without taking a writer ticket.
        let withinBudget = trapped &- (unsafe job.pointee.start) < budget
        let valid: Bool
        switch number {
        case 3, 475, 551:
            #if NATIVE_DISK
            if number != 551, let epoch = unsafe job.pointee.nativePread?.epoch {
                valid = NativeFiles.snapshotEpoch.current == epoch
            } else {
                valid = SMP.writerGeneration == (unsafe job.pointee.ticket)
            }
            #else
            valid = SMP.writerGeneration == (unsafe job.pointee.ticket)
            #endif
        case 24, 25, 43, 47, 253:
            // A single thread cannot change its own credentials between
            // fast calls. A sibling might have changed them in exclusive dispatch.
            valid = (unsafe job.pointee.copyoutSlot) >= 0 ||
                SMP.writerGeneration == (unsafe job.pointee.ticket)
        default:
            // Reparenting drains the child's lease before changing ppid.
            // PID, TID, clock resolution and monotonic origin are stable.
            valid = true
        }
        #if FULL_BASE
        if mode.enabled && syscall && fastCalls < 1023 && withinBudget && number == 3 && valid,
           unsafe job.pointee.copyoutSlot >= 0,
           unsafe fastSequentialRead(job, entry, number) { continue }
        #endif
        // The dispatcher snapshots each descriptor. An image range or a
        // complete tiny native-file copy is frozen in this Job until the
        // next ordinary trap. Different fds, restricted capabilities, long reads
        // and non-private destinations continue to live dispatch.
        if syscall && fastCalls < 1023 && withinBudget && number == 475 && valid,
           unsafe job.pointee.copyoutSlot >= 0 {
            let indirect = entry == 0 || entry == 198
            let fd = indirect ? unsafe job.pointee.frame.x1 : unsafe job.pointee.frame.x0
            let output = indirect ? unsafe job.pointee.frame.x2 : unsafe job.pointee.frame.x1
            let count = indirect ? unsafe job.pointee.frame.x3 : unsafe job.pointee.frame.x2
            let position = indirect ? unsafe job.pointee.frame.x4 : unsafe job.pointee.frame.x3
            let descriptor = unsafe job.pointee.preadDescriptor
            // Sequential snapshots have no positioned descriptor.
            if descriptor != .max && fd == descriptor && count <= 256 && position <= Int.max {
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
        #if arch(x86_64)
        let writeFault = exit == 0x8000_0000_0000_070e
        // Indirect mmap needs an additional argument on the user stack.
        let directArgs = number != 477 || entry == number
        #else
        let writeFault = exit >> 26 == 0x24 && exit & 0x7ff == 0x4f
        let directArgs = true
        #endif
        if writeFault && fastCalls < 1023 && withinBudget, unsafe job.pointee.runtime != 0,
           let version = unsafe Scheduler.privateFault(job.pointee.runtime, identity: job.pointee.identity!,
               vm: job.pointee.vmSlot, cpu: Int(cpu), address: job.pointee.frame.far) {
            unsafe job.pointee.privateFaults &+= 1
            unsafe job.pointee.version = version
            continue
        }
        if syscall && directArgs && fastCalls < 1023 && withinBudget, let call = SMP.LiveCall(rawValue: number),
           unsafe job.pointee.runtime != 0 {
            var frame = unsafe job.pointee.frame
            if entry != number {
                // Keep the original trap intact if full dispatch needs to retry.
                frame.x8 = number
                frame.x0 = frame.x1
                frame.x1 = frame.x2
                frame.x2 = frame.x3
                frame.x3 = frame.x4
                #if arch(arm64)
                frame.x4 = frame.x5
                frame.x5 = frame.x6
                #endif
            }
            if let result = unsafe Scheduler.concurrentIO(job.pointee.runtime, identity: job.pointee.identity!,
                        vm: job.pointee.vmSlot, cpu: Int(cpu), frame: frame, version: &job.pointee.version) {
                unsafe job.pointee.transfers[call.index] &+= 1
                unsafe job.pointee.ioCalls &+= 1
                unsafe job.pointee.frame.x8 = number
                unsafe result.apply(to: &job.pointee.frame)
                continue
            }
        }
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
               output != 0, timezone == 0,
               SMP.writerGeneration == (unsafe job.pointee.ticket),
               let stamp = wall.at(trapped),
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
        // The descriptor table was stable while encoding this private
        // FreeBSD stat. The ticket check above orders it before writers.
        if syscall && fastCalls < 1023 && withinBudget && number == 551 && valid,
           unsafe job.pointee.copyoutSlot >= 0,
           let snapshot = unsafe job.pointee.stat {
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
        // mappings need ordinary fault and COW handling in exclusive dispatch.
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
        if syscall && fastCalls < 1023 && withinBudget && valid, let value {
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
