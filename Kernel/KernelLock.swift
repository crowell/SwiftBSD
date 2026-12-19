#if hasFeature(Embedded)
extension SMP {
    // Giant protects the legacy VM, filesystem and device state. The
    // scheduler lock protects the execution reservations. Order is always
    // Giant then scheduler. Neither crosses a user entry, join or idle wait.
    private struct Reservations {
        var owners = InlineArray<4, Identity?>(repeating: nil)
        var vmSlots = InlineArray<4, Int>(repeating: -1)
        var active = ProcessSlots<UInt8>(repeating: 0)
        var mask: UInt8 = 0

        mutating func reserve(_ cpu: Int, _ owner: Identity, vm: Int) {
            precondition(owners[cpu] == nil)
            for i in 0..<4 { precondition(owners[i]?.slot != owner.slot) }
            owners[cpu] = owner
            vmSlots[cpu] = vm
            precondition(active[vm] & (1 << cpu) == 0)
            active[vm] |= 1 << cpu
            mask |= 1 << cpu
        }
    }

    nonisolated(unsafe) private static var running = Reservations()

    // Take the lock before forming a Swift inout access to shared storage.
    // Callbacks must neither wait nor call another lock-taking operation.
    @inline(__always)
    private static func scheduler<T>(_ body: (inout Reservations) -> T) -> T {
        take(.scheduler)
        defer { drop(.scheduler) }
        return unsafe body(&running)
    }

    static func activeCPUs(_ vmSlot: Int) -> UInt8 {
        scheduler { $0.active[vmSlot] }
    }

    // Access only under Giant. No CPU touches the idle root's user
    // mappings after a handoff until it has invalidated stale entries.
    nonisolated(unsafe) private static var lastCPU: UInt64 = 0

    // A CPU leaves its private translation root and relinquishes its
    // reservation BEFORE queuing for Giant. Thus a VM writer can wait for
    // just its readers, even if they all trap while the writer holds Giant.
    // No reader can re-enter until it takes Giant and reserves again.
    nonisolated(unsafe) private static var versions = ProcessSlots<UInt64>(repeating: 0)

    static func version(_ slot: Int) -> UInt64 { unsafe versions[slot] }

    static func reserveUser(_ cpu: Int, _ identity: Identity, vm: Int) {
        requireGiant()
        scheduler { $0.reserve(cpu, identity, vm: vm) }
    }

    static func returned(_ cpu: Int, _ identity: Identity, vm: Int) {
        requireUnlocked()
        scheduler { state in
            precondition(state.owners[cpu] == identity && state.vmSlots[cpu] == vm)
            state.active[vm] &= ~(1 << cpu)
            state.mask &= ~(1 << cpu)
            state.owners[cpu] = nil
            state.vmSlots[cpu] = -1
        }
    }

    static func quiesce(_ vm: Int) {
        guard count > 1 else { return }
        requireGiant()
        unsafe versions[vm] &+= 1
        waitForReaders(vm)
    }

    // Also used for short critical sections over libthr words. Giant
    // excludes new readers. Existing readers drop their leases before
    // acquiring Giant, and a data update does not invalidate saved faults.
    static func waitForReaders(_ vm: Int) {
        guard count > 1 else { return }
        requireGiant()
        while activeCPUs(vm) != 0 { smp_relax() }
    }

    static func enterScheduler() {
        take(.giant)
        let cpu = smp_cpu_id()
        // Secondary CPUs switch to private roots before touching user
        // aliases. CPU 0 may reuse the boot root without a root switch.
        if cpu == 0 && (unsafe lastCPU) != cpu { UserSpace.refreshWindow() }
        unsafe lastCPU = cpu
    }

    static func acquireKernel() {
        #if VM_CHECKS
        // The VM test deliberately retains several reservations and
        // verifies exclusive handoff. Production scheduling never polls
        // the global mask, including at startup and shutdown.
        while true {
            take(.giant)
            if scheduler({ $0.mask == 0 }) {
                let cpu = smp_cpu_id()
                if unsafe lastCPU != cpu {
                    UserSpace.refreshWindow()
                    unsafe lastCPU = cpu
                }
                return
            }
            drop(.giant)
            smp_relax()
        }
        #else
        enterScheduler()
        #endif
    }

    static func releaseKernel() {
        UserSpace.leaveWindow()
        drop(.giant)
    }

    #if VM_CHECKS
    static func depart(_ jobs: Span<Job>, mask: UInt8) {
        requireGiant()
        scheduler { state in
            precondition(state.mask == 0 && mask != 0 && mask >> count == 0)
            for cpu in 0..<4 where mask & (1 << cpu) != 0 {
                state.reserve(cpu, jobs[cpu].identity!, vm: jobs[cpu].vmSlot)
            }
        }
        releaseKernel()
    }

    // Only the original dispatcher calls this, after every AP has published
    // its result. Reacquire before dropping reservations or using snapshots.
    static func resumeKernel(_ mask: UInt8) {
        take(.giant)
        scheduler { state in
            precondition(state.mask == mask)
            for cpu in 0..<4 where mask & (1 << cpu) != 0 {
                let vm = state.vmSlots[cpu]
                precondition(state.owners[cpu] != nil && state.active[vm] & (1 << cpu) != 0)
                state.active[vm] &= ~(1 << cpu)
                state.vmSlots[cpu] = -1
                state.owners[cpu] = nil
            }
            state.mask = 0
        }
    }

    #endif

    static func runSolo(_ frame: inout UserFrame) -> UInt64 {
        // No other user loop exists, so no reader needs to advertise
        // a lease and there is no scheduler ticket to acquire.
        precondition(userCount == 1)
        releaseKernel()
        defer { enterScheduler() }
        return enterUser(&frame, on: 0)
    }

    static func idle(until deadline: UInt64) -> UInt64 {
        releaseKernel()
        requireUnlocked()
        let result = clock_wait(deadline)
        acquireKernel()
        return result
    }
}
#endif
