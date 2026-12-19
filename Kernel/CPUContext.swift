#if hasFeature(Embedded)
extension SMP {
    // A CPU owns its execution context. A schedulable thread carries
    // SMP.Context across migrations, including its affinity and usage.
    // PID and TID are user-visible and reusable. Keep a distinct identity
    // for a saved thread and the lifetime of the process that owns it.
    struct Identity: Equatable {
        let process: UInt64
        let slot: Int
        let generation: UInt64
    }

    struct Execution: Equatable {
        let identity: Identity
        let pid: UInt64
        let tid: UInt64
        // RFSPAWN may use the parent's VM. A zero root means the currently
        // activated tables, not a missing address space.
        let vmSlot: Int
        let translationRoot: UInt64
    }

    private struct Processor {
        var id: UInt64 = .max
        var current: Execution?
        var inUser = false
        var giant: UInt64?
        var scheduler: UInt64?
        var traps: UInt64 = 0
        var minimumStack: UInt64 = .max

        mutating func checkStack() {
            let remaining = smp_stack_remaining(id)
            precondition(remaining >= 4096)
            minimumStack = min(minimumStack, remaining)
        }
    }

    // Separate storage prevents simultaneous inout borrows of a containing
    // array. Only the owning CPU enters these scopes. Interrupt assembly
    // saves the frame and returns before Swift resumes. No borrow spans
    // user execution, a mailbox operation or a call into the scheduler.
    nonisolated(unsafe) private static var boot = Processor()
    nonisolated(unsafe) private static var ap1 = Processor()
    nonisolated(unsafe) private static var ap2 = Processor()
    nonisolated(unsafe) private static var ap3 = Processor()

    @inline(__always)
    private static func local<T>(_ id: UInt64, _ body: (inout Processor) -> T) -> T {
        switch id {
        case 0: return unsafe body(&boot)
        case 1: return unsafe body(&ap1)
        case 2: return unsafe body(&ap2)
        case 3: return unsafe body(&ap3)
        default: preconditionFailure()
        }
    }

    enum Lock: UInt64 { case giant, scheduler }

    // Interrupt entry never takes these locks and a CPU cannot migrate
    // while running kernel code. Reject recursion before taking a ticket.
    static func take(_ lock: Lock) {
        let id = smp_cpu_id()
        local(id) { cpu in
            precondition(cpu.id == id && !cpu.inUser && cpu.scheduler == nil)
            precondition(lock == .scheduler || cpu.giant == nil)
        }
        let ticket = smp_ticket_take(lock.rawValue)
        local(id) { cpu in
            if lock == .giant { cpu.giant = ticket }
            else { cpu.scheduler = ticket }
        }
    }

    static func drop(_ lock: Lock) {
        let id = smp_cpu_id()
        let ticket = local(id) { cpu -> UInt64 in
            precondition(cpu.id == id && !cpu.inUser)
            if lock == .scheduler {
                let result = cpu.scheduler!
                cpu.scheduler = nil
                return result
            }
            precondition(cpu.scheduler == nil)
            let result = cpu.giant!
            cpu.giant = nil
            return result
        }
        smp_ticket_drop(lock.rawValue, ticket)
    }

    // The next ticket after ours, even if other CPUs are already queued.
    // A fast syscall may use a snapshot of mutable state only if no new
    // owner could have entered the kernel since we made the copy.
    static var snapshotTicket: UInt64 {
        local(smp_cpu_id()) { $0.giant! &+ 1 }
    }

    static func requireGiant() {
        local(smp_cpu_id()) { precondition($0.giant != nil && $0.scheduler == nil) }
    }

    static func requireUnlocked() {
        local(smp_cpu_id()) { precondition($0.giant == nil && $0.scheduler == nil) }
    }

    static func initializeCPU(_ id: UInt64) {
        precondition(smp_cpu_id() == id)
        local(id) { cpu in
            precondition(cpu.id == .max)
            cpu.id = id
            cpu.checkStack()
        }
    }

    static func bind(_ id: UInt64, _ owner: Execution) {
        local(id) { cpu in
            precondition(cpu.id == id && cpu.current == nil && !cpu.inUser)
            precondition(owner.identity.process != 0 && owner.identity.generation != 0)
            precondition(owner.pid > 0 && owner.tid > 0 && owner.vmSlot >= 0 &&
                         owner.vmSlot < ProcessCapacity.count)
            cpu.checkStack()
            cpu.current = owner
        }
    }

    static func unbind(_ id: UInt64) -> Execution {
        local(id) { cpu in
            precondition(cpu.id == id && !cpu.inUser)
            cpu.checkStack()
            let owner = cpu.current!
            cpu.current = nil
            return owner
        }
    }

    // The trap stubs use the supplied frame only inside this scope. Do
    // not retain a pointer to a temporary Swift inout after the return.
    @inline(__always)
    static func enterUser(_ frame: inout UserFrame, on id: UInt64, retry: Bool = false) -> UInt64 {
        let root = local(id) { cpu in
            precondition(!cpu.inUser && cpu.scheduler == nil && cpu.giant == nil)
            cpu.inUser = true
            return cpu.current!.translationRoot
        }
        let exit: UInt64
        if id == 0 && root == 0 {
            exit = unsafe run_user(&frame)
        } else {
            exit = withUnsafeMutablePointer(to: &frame) { pointer in
                let address = UInt64(UInt(bitPattern: pointer))
                return retry ? smp_user_retry(address, id) : smp_user_run(address, id)
            }
        }
        local(id) { cpu in
            cpu.inUser = false
            cpu.traps &+= 1
        }
        return exit
    }

    static var current: Execution {
        local(smp_cpu_id()) { $0.current! }
    }
}
#endif
