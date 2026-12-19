// FreeBSD 15.2 usr.bin/top/machine.c reads 32-bit managed page counts,
// an LP64 byte count for the buffer cache and 64-bit swap page counters.
enum TopMemory {
    #if hasFeature(Embedded)
    private static var usage: FrameAllocator.Usage { UserSpace.frameUsage }
    static var userWired: UInt64 { UserSpace.userWiredPages }
    #else
    // Host tests supply the small snapshot without copying a frame pool.
    nonisolated(unsafe) static var snapshot = FrameAllocator.Usage()
    private static var usage: FrameAllocator.Usage { unsafe snapshot }
    static var userWired: UInt64 { UInt64(usage.wired) }
    #endif

    static var total: UInt32 { UInt32(FrameAllocator.capacity) }
    static var free: UInt32 { total - UInt32(usage.resident) }
    static var wired: UInt32 { UInt32(usage.wired) }
    static var active: UInt32 { UInt32(usage.resident - usage.wired) }

    // Reclaim goes directly from a resident page to the swap device.
    // There is no inactive queue or asynchronous laundry worker.
    static var inactive: UInt32 { 0 }
    static var laundry: UInt32 { 0 }

    static var bufferBytes: UInt64 {
        var bytes: UInt64 = 0
        #if hasFeature(Embedded) && STORAGE
        bytes += Filesystem.diskBufferBytes
        #endif
        #if hasFeature(Embedded) && NATIVE_DISK && !XFCE
        bytes += NativeFiles.bufferBytes
        #endif
        return bytes
    }

    static var swapPagesIn: UInt64 { SwapDevice.pagesIn }
    static var swapPagesOut: UInt64 { SwapDevice.pagesOut }

    // Exclusive dispatch serializes updates from the executing CPU. Counters persist
    // across process and scheduler exits.
    struct Events {
        var switches: UInt64 = 0
        var syscalls: UInt64 = 0
        // Published only by the boot CPU after all secondary jobs join.
        // The diagnostic sysctl makes the AP fast path observable in tests.
        var smpFastCalls = InlineArray<4, UInt64>(repeating: 0)
        // Rows are indexed by hardware CPU then decoded FreeBSD syscall
        // number. Count once on normal dispatch, excluding worker batches.
        var dispatched = InlineArray<4, InlineArray<640, UInt64>>(
            repeating: InlineArray(repeating: 0))
        var interrupts: UInt64 = 0
        var traps: UInt64 = 0
        var faults: UInt64 = 0
        var forks: UInt64 = 0
        var vforks: UInt64 = 0
        var rforks: UInt64 = 0
        var forkPages: UInt64 = 0
        var vforkPages: UInt64 = 0
        var rforkPages: UInt64 = 0

        mutating func fork(syscall: UInt64, flags: UInt64, data: UInt64, stack: UInt64) {
            // kern_fork.c classifies the effective flags. rfork(RFSPAWN)
            // uses vfork flags and a descriptor adds RFPROCDESC. Count
            // only vm_dsize and vm_ssize in pages for a committed child.
            let pages = (data + stack) / 4096
            if syscall == 2 || (syscall == 251 && flags == 0x14) { // RFFDG | RFPROC
                forks &+= 1
                forkPages &+= pages
            } else if syscall == 66 || (syscall == 251 && flags == 1 << 31) {
                vforks &+= 1
                vforkPages &+= pages
            } else {
                rforks &+= 1
                rforkPages &+= pages
            }
        }
    }

    nonisolated(unsafe) static var events = Events()
    static var switches: UInt64 { unsafe events.switches }
    static var syscalls: UInt64 { unsafe events.syscalls }
    static var interrupts: UInt64 { unsafe events.interrupts }
    static var traps: UInt64 { unsafe events.traps }
    static var faults: UInt64 { unsafe events.faults }
    static var forks: UInt64 { unsafe events.forks }
    static var vforks: UInt64 { unsafe events.vforks }
    static var rforks: UInt64 { unsafe events.rforks }
    static var forkPages: UInt64 { unsafe events.forkPages }
    static var vforkPages: UInt64 { unsafe events.vforkPages }
    static var rforkPages: UInt64 { unsafe events.rforkPages }

    struct Tasks {
        var virtualPages: UInt64 = 0
        private(set) var runnable: UInt16 = 0
        private(set) var diskWait: UInt16 = 0
        private(set) var sleeping: UInt16 = 0

        mutating func thread(ready: Bool, priority: UInt8) {
            // FreeBSD vm_meter.c classifies sleepers by PZERO (45).
            if ready { runnable += 1 }
            else if priority <= 45 { diskWait += 1 }
            else { sleeping += 1 }
        }
    }

    // The serialized scheduler publishes this immediately before a
    // vm.vmtotal read. Other sysctls need no task or thread scan.
    nonisolated(unsafe) static var tasks = Tasks()

    // FreeBSD 15.2 sys/vmmeter.h, struct vmtotal. All live mappings
    // are active here. A shared COW frame or read-only snapshot has
    // resident backing until the last owner drops it. A private zero
    // reservation does not own a share of the permanent zero page.
    static func writeTotal(_ bytes: inout MutableSpan<UInt8>) {
        let sample = unsafe tasks
        let physical = usage
        let resident = UInt64(physical.resident), shared = UInt64(physical.shared)
        let freePages = UInt64(FrameAllocator.capacity - physical.resident)
        // No thread sleeps for page allocation or process swap-in.
        // t_pw, t_sw and the three padding fields therefore stay zero.
        let queues = UInt64(sample.runnable) | UInt64(sample.diskWait) << 16 |
                     UInt64(sample.sleeping) << 48
        let words: InlineArray<11, UInt64> = [
            sample.virtualPages, sample.virtualPages, resident, resident,
            shared, shared, shared, shared, freePages, queues, 0
        ]
        for i in 0..<bytes.count {
            bytes[i] = UInt8(truncatingIfNeeded: words[i / 8] >> (8 * (i % 8)))
        }
    }
}
