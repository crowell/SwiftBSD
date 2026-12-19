#if hasFeature(Embedded)
import Synchronization

extension SMP {
    // Giant serializes grants. Each CPU alone retires its translation
    // lease before requesting Giant again. A writer holding Giant can
    // observe leases draining without taking a second lock on every poll.
    // Encode the stable thread cell and VM together. Zero denotes idle.
    private static let bootLease = Atomic<Int>(0)
    private static let lease1 = Atomic<Int>(0)
    private static let lease2 = Atomic<Int>(0)
    private static let lease3 = Atomic<Int>(0)

    @inline(__always)
    private static func withLease<T>(_ cpu: Int, _ body: (borrowing Atomic<Int>) -> T) -> T {
        switch cpu {
        case 0: return body(bootLease)
        case 1: return body(lease1)
        case 2: return body(lease2)
        case 3: return body(lease3)
        default: preconditionFailure()
        }
    }

    @inline(__always)
    private static func token(_ identity: Identity, vm: Int) -> Int {
        precondition(vm >= 0 && vm < 256 && identity.slot >= 0)
        return ((identity.slot + 1) << 8) | vm
    }

    static func activeCPUs(_ vmSlot: Int) -> UInt8 {
        var mask: UInt8 = 0
        for cpu in 0..<Int(count) {
            let value = withLease(cpu) { $0.load(ordering: .acquiring) }
            if value != 0 && value & 255 == vmSlot { mask |= 1 << cpu }
        }
        return mask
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
        let value = token(identity, vm: vm)
        // With Giant held no new reader can appear between these loads.
        for other in 0..<Int(count) where other != cpu {
            let present = withLease(other) { $0.load(ordering: .acquiring) }
            precondition(present >> 8 != value >> 8)
        }
        withLease(cpu) { cell in
            precondition(cell.load(ordering: .relaxed) == 0)
            cell.store(value, ordering: .releasing)
        }
    }

    static func returned(_ cpu: Int, _ identity: Identity, vm: Int) {
        requireUnlocked()
        precondition(cpu == smp_cpu_id())
        // execute() checked the complete identity (including generation)
        // and switched away from the private root before reaching here.
        withLease(cpu) { cell in
            precondition(cell.load(ordering: .relaxed) == token(identity, vm: vm))
            cell.store(0, ordering: .releasing)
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
        if activeCPUs(vm) == 0 { return }
        drainLeases()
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
            if reservedCPUs == 0 {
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
    private static var reservedCPUs: UInt8 {
        var mask: UInt8 = 0
        for cpu in 0..<Int(count) where withLease(cpu, { $0.load(ordering: .acquiring) }) != 0 {
            mask |= 1 << cpu
        }
        return mask
    }

    static func depart(_ jobs: Span<Job>, mask: UInt8) {
        requireGiant()
        precondition(reservedCPUs == 0 && mask != 0 && mask >> count == 0)
        for cpu in 0..<4 where mask & (1 << cpu) != 0 {
            reserveUser(cpu, jobs[cpu].identity!, vm: jobs[cpu].vmSlot)
        }
        releaseKernel()
    }

    // Only the VM fixture holds multiple reservations through a join.
    static func resumeKernel(_ mask: UInt8) {
        take(.giant)
        precondition(reservedCPUs == mask)
        for cpu in 0..<4 where mask & (1 << cpu) != 0 {
            withLease(cpu) { $0.store(0, ordering: .releasing) }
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
