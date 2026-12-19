#if VM_CHECKS
// Hold the directory writer until every secondary has reserved a ticket. Only the
// atomic ticket allocation is awaited here. No worker needs the lock
// to reserve one. Join after release and verify every handoff.
enum KernelLockChecks {
    nonisolated(unsafe) private static var total: UInt64 = 0
    nonisolated(unsafe) private static var seen: UInt64 = 0

    static func run() {
        let n = SMP.count
        SMP.acquireKernel()
        let start = SMP.writerGeneration
        for cpu in 1..<n {
            smp_submit(cpu, { KernelLockChecks.contend($0, $1, $2, $3) }, cpu, 0, 0, 0)
        }
        let deadline = clock_ticks() &+ 5 * clock_frequency()
        while SMP.writerGeneration &- start < n - 1 {
            if clock_ticks() >= deadline { Console.failure("SMP ticket allocation") }
            smp_relax()
        }
        SMP.releaseKernel()
        _ = contend(0, 0, 0, 0)
        SMP.requireUnlocked()
        for cpu in 1..<n where smp_join(cpu) != cpu {
            Console.failure("SMP lock identity")
        }
        SMP.acquireKernel()
        guard unsafe total == n * 128 && seen == (1 << n) - 1 else {
            Console.failure("SMP lost lock handoff")
        }
        SMP.releaseKernel()
        if n > 1 {
            shared(n, cancel: false)
            shared(n, cancel: true)
        }
        Console.write("SMP lock handoffs passed CPUs=")
        Console.hex(n)
        Console.write("\n")
    }

    // Queue readers behind a writer, then either release them as one
    // cohort or cancel them while holding the write grant. The latter
    // models a writer waiting for their outstanding VM leases.
    private static func shared(_ count: UInt64, cancel: Bool) {
        SMP.acquireKernel()
        for cpu in 1..<count {
            smp_submit(cpu, { _, _, _, _ in
                guard SMP.borrowDirectory() else { return 0 }
                SMP.returnDirectory()
                return 1
            }, 0, 0, 0, 0)
        }
        let deadline = clock_ticks() &+ 5 * clock_frequency()
        while SMP.directoryReaders != count - 1 {
            if clock_ticks() >= deadline { Console.failure("SMP shared admission") }
            smp_relax()
        }
        if cancel { SMP.drainLeases() }
        else { SMP.releaseKernel() }
        for cpu in 1..<count where smp_join(cpu) != (cancel ? 0 : 1) {
            Console.failure("SMP reader handoff")
        }
        if cancel { SMP.releaseKernel() }
        precondition(SMP.directoryReaders == 0)
    }

    private static func contend(_ cpu: UInt64, _ b: UInt64, _ c: UInt64, _ d: UInt64) -> UInt64 {
        for _ in 0..<128 {
            SMP.acquireKernel()
            SMP.requireWriter()
            let old = unsafe total
            smp_relax()
            unsafe total = old + 1
            unsafe seen |= 1 << cpu
            SMP.releaseKernel()
        }
        return smp_cpu_id()
    }
}

// Exercise the same VM operations as copyin/copyout on each CPU, with
// identical addresses in unrelated VMs. Writers hold the directory exclusively.
// During the reader phase the mappings are resident and immutable.
enum AddressSpaceChecks {
    private static let data = AnonymousMemory.lowerBound
    private static let page: UInt64 = 4096

    private static func slot(_ index: Int) -> Int {
        // Include the dynamically backed last slot in package guests.
        index == 0 ? 0 : Int(UserSpace.pidMax) - index
    }

    #if XFCE && PACKAGES
    private static func sparse(_ i: UInt64) -> UInt64 {
        AnonymousMemory.sparseStart + (i << 30)
    }
    #endif

    private static func split(_ cpu: UInt64, _ seed: UInt64) -> UInt64 {
        SMP.acquireKernel()
        defer { SMP.releaseKernel() }
        UserSpace.activate(slot(Int(cpu)))
        let byte = UInt8(seed + cpu)
        guard smp_cpu_id() == cpu, UserSpace.read(data, 1, { $0[0] }) == UInt8(seed),
              UserSpace.write(data, 1, { $0[0] = byte }),
              UserSpace.read(data, 1, { $0[0] }) == byte,
              UserSpace.change(data, page, nil), !UserSpace.accessible(data, 1),
              UserSpace.populate(data, page, 3),
              UserSpace.write(data, 1, { $0[0] = byte }) else { return 0 }
        #if XFCE && PACKAGES
        for i in 0..<UInt64(24) {
            guard UserSpace.write(sparse(i), 1, { $0[0] = byte + UInt8(i) }) else { return 0 }
        }
        #endif
        return cpu
    }

    private static func probe(_ cpu: UInt64, _ root: UInt64, _ index: UInt64, _ seed: UInt64) -> UInt64 {
        let vm = slot(Int(index))
        UserSpace.enterWindow(root, slot: vm, cpu: cpu)
        defer { UserSpace.leaveWindow() }
        let byte = UInt8(seed + index)
        guard smp_cpu_id() == cpu, SMP.activeCPUs(vm) & (1 << cpu) != 0 else { return 0 }
        for _ in 0..<32 {
            guard UserSpace.read(data, 1, { $0[0] }) == byte else { return 0 }
            smp_relax()
        }
        #if XFCE && PACKAGES
        for i in 0..<UInt64(24) {
            guard UserSpace.read(sparse(i), 1, { $0[0] }) == byte + UInt8(i) else { return 0 }
        }
        #endif
        return 1
    }

    // A writer outside the user round must retry without holding the directory writer.
    // Let CPU 0 keep a translation cached while CPU 1 waits to split a
    // COW mapping. After handoff CPU 0 must see the replacement frame,
    // even though it still has the same root and process selected.
    private static func writer(_ seed: UInt64) -> UInt64 {
        SMP.acquireKernel()
        defer { SMP.releaseKernel() }
        guard SMP.activeCPUs(0) == 0 else { return 0 }
        UserSpace.activate(0)
        return UserSpace.write(data, 1, { $0[0] = UInt8(seed + 9) }) ? 1 : 0
    }

    private static func handoff(_ seed: UInt64) {
        var jobs = InlineArray<4, SMP.Job>(repeating: SMP.Job())
        jobs[0].identity = SMP.Identity(process: 1, slot: 0, generation: seed)
        jobs[0].vmSlot = 0
        SMP.depart(jobs.span, mask: 1)
        let first = SMP.writerGeneration
        smp_submit(1, { seed, _, _, _ in AddressSpaceChecks.writer(seed) }, seed, 0, 0, 0)
        // Only the writer requests tickets until resumeKernel. The second
        // ticket proves it hit the active round and released its first.
        let deadline = clock_ticks() &+ 5 * clock_frequency()
        while SMP.writerGeneration &- first < 2 {
            if clock_ticks() >= deadline { Console.failure("SMP VM writer retry") }
            smp_relax()
        }
        guard UserSpace.read(data, 1, { $0[0] }) == UInt8(seed) else {
            Console.failure("SMP VM early mutation")
        }
        // CPU 0 is the round's sole participant. CPU 1 needs the directory writer to
        // finish its separate write, so join only after releasing it.
        SMP.resumeKernel(1)
        SMP.releaseKernel()
        SMP.requireUnlocked()
        let result = smp_join(1)
        SMP.acquireKernel()
        guard result == 1, UserSpace.read(data, 1, { $0[0] }) == UInt8(seed + 9),
              UserSpace.write(data, 1, { $0[0] = UInt8(seed) })
        else { Console.failure("SMP VM stale translation after handoff") }
    }

    // Keep a real translation lease on CPU 0. A writer in a different
    // VM must be able to take the directory writer, change PTEs and return independently.
    private static func independent(_ seed: UInt64) {
        let owner = SMP.Identity(process: 1, slot: 0, generation: seed)
        let version = SMP.version(0)
        SMP.reserveUser(0, owner, vm: 0)
        SMP.releaseKernel()
        smp_submit(1, { _, _, _, _ in
            SMP.enterScheduler()
            defer { SMP.releaseKernel() }
            let child = AddressSpaceChecks.slot(1)
            UserSpace.activate(child)
            guard SMP.activeCPUs(0) == 1, SMP.activeCPUs(child) == 0,
                  UserSpace.change(AddressSpaceChecks.data, AddressSpaceChecks.page, 1),
                  UserSpace.change(AddressSpaceChecks.data, AddressSpaceChecks.page, 3)
            else { return 0 }
            return 1
        }, 0, 0, 0, 0)
        let ok = smp_join(1)
        SMP.returned(0, owner, vm: 0)
        SMP.acquireKernel()
        guard ok == 1 && SMP.version(0) == version && SMP.activeCPUs(0) == 0 else {
            Console.failure("unrelated VM blocked")
        }
    }

    private static func readers(_ seed: UInt64, rotate: Int, shared: Bool) {
        let n = Int(SMP.count), mask = UInt8((1 << n) - 1)
        var jobs = InlineArray<4, SMP.Job>(repeating: SMP.Job())
        var indices = InlineArray<4, Int>(repeating: 0)
        for cpu in 0..<n {
            let i = shared ? 0 : (cpu + rotate) % n
            indices[cpu] = i
            jobs[cpu].identity = SMP.Identity(process: UInt64(i + 1), slot: cpu, generation: seed)
            jobs[cpu].vmSlot = slot(i)
            jobs[cpu].translationRoot = UserSpace.workerRoot(slot(i), cpu: cpu)
        }
        SMP.depart(jobs.span, mask: mask)
        for cpu in 0..<n {
            precondition(SMP.activeCPUs(slot(indices[cpu])) == (shared ? mask : 1 << cpu))
        }
        for cpu in 1..<n {
            smp_submit(UInt64(cpu), { AddressSpaceChecks.probe($0, $1, $2, $3) },
                       UInt64(cpu), jobs[cpu].translationRoot, UInt64(indices[cpu]), seed)
        }
        var ok = probe(0, jobs[0].translationRoot, UInt64(indices[0]), seed) == 1
        SMP.requireUnlocked()
        for cpu in 1..<n where smp_join(UInt64(cpu)) != 1 { ok = false }
        SMP.resumeKernel(mask)
        for i in 0..<n { precondition(SMP.activeCPUs(slot(i)) == 0) }
        guard ok, UserSpace.read(data, 1, { $0[0] }) == UInt8(seed) else {
            Console.failure("SMP user alias isolation")
        }
    }

    static func run() {
        let n = SMP.count
        let initial = UserSpace.availableFrames
        for generation in 1...UInt64(2) {
            let seed = generation * 64
            UserSpace.activate(0)
            guard UserSpace.populate(data, page, 3), UserSpace.write(data, 1, { $0[0] = UInt8(seed) })
            else { Console.failure("SMP VM parent") }
            #if XFCE && PACKAGES
            // More populated GiB regions than the old worker root could fit.
            for i in 0..<UInt64(24) {
                let va = sparse(i)
                guard UserSpace.prepareSparse(va..<(va + page)),
                      UserSpace.change(va, page, 3),
                      UserSpace.write(va, 1, { $0[0] = UInt8(seed + i) })
                else { Console.failure("SMP sparse setup") }
            }
            #endif
            for cpu in 1..<n where !UserSpace.clone(into: slot(Int(cpu))) {
                Console.failure("SMP VM clone")
            }
            if n > 1 {
                handoff(seed)
                independent(seed)
            }
            SMP.releaseKernel()
            for cpu in 1..<n {
                smp_submit(cpu, { id, seed, _, _ in AddressSpaceChecks.split(id, seed) }, cpu, seed, 0, 0)
            }
            SMP.requireUnlocked()
            for cpu in 1..<n where smp_join(cpu) != cpu { Console.failure("SMP VM COW and remap") }
            SMP.acquireKernel()
            readers(seed, rotate: 0, shared: false)
            readers(seed, rotate: 1, shared: false)
            readers(seed, rotate: 0, shared: true)
            // Destroy while the worker directories still name child tables.
            readers(seed, rotate: 0, shared: false)
            for cpu in 0..<n { UserSpace.destroy(slot(Int(cpu))) }
            guard UserSpace.availableFrames == initial else { Console.failure("SMP VM frame leak") }
        }
        Console.write("SMP address spaces passed CPUs=")
        Console.hex(n)
        Console.write("\n")
    }
}

// Run immediately after UserSpace.initialize(), before the first executable.
// These checks use the guest's real leaf tables, physical frames and MMU.
enum MemoryChecks {
    #if XFCE && PACKAGES
    private static func workerCopyin(initial: Int) {
        let base = AnonymousMemory.lowerBound, page: UInt64 = 4096
        let edge = base + page - 2
        let stack = UInt64(InitialStack.maximumBytes)
        var bytes = InlineArray<256, UInt8>(repeating: 0xaa)
        guard UserSpace.populate(base, 2 * page, 3),
              UserSpace.write(edge, 4, { $0[0] = 0x41; $0[1] = 0x42; $0[2] = 0x43; $0[3] = 0x44 }),
              UserSpace.workerReadPrivate(0, stackBytes: stack, at: edge, count: 4, into: &bytes),
              bytes[0] == 0x41 && bytes[1] == 0x42 && bytes[2] == 0x43 && bytes[3] == 0x44,
              UserSpace.clone(into: 1) else { Console.failure("VM worker copyin setup") }
        // The parent alias stays active while copyin walks the child's COW
        // tables. A child split must change only that child's result.
        guard UserSpace.workerReadPrivate(1, stackBytes: stack, at: edge, count: 4, into: &bytes),
              bytes[0] == 0x41 else { Console.failure("VM worker copyin COW") }
        UserSpace.activate(1)
        guard UserSpace.write(edge, 1, { $0[0] = 0x77 }) else { Console.failure("VM worker split") }
        UserSpace.activate(0)
        guard UserSpace.workerReadPrivate(1, stackBytes: stack, at: edge, count: 4, into: &bytes),
              bytes[0] == 0x77,
              UserSpace.workerReadPrivate(0, stackBytes: stack, at: edge, count: 4, into: &bytes),
              bytes[0] == 0x41 else { Console.failure("VM worker process isolation") }
        let stackPage = UserSpace.vmMapWorkerStackPage()
        guard UserSpace.write(stackPage + 7, 1, { $0[0] = 0x5a }),
              UserSpace.workerReadPrivate(0, stackBytes: stack, at: stackPage + 7,
                                          count: 1, into: &bytes), bytes[0] == 0x5a,
              UserSpace.change(stackPage, page, nil, stack: true)
        else { Console.failure("VM worker main stack") }
        UserSpace.activate(1)
        guard UserSpace.change(base + page, page, 0) else { Console.failure("VM worker protect") }
        UserSpace.activate(0)
        for i in 0..<4 { bytes[i] = 0xaa }
        guard !UserSpace.workerReadPrivate(1, stackBytes: stack, at: edge, count: 4, into: &bytes),
              bytes[0] == 0xaa && bytes[1] == 0xaa && bytes[2] == 0xaa && bytes[3] == 0xaa,
              !UserSpace.workerReadPrivate(0, stackBytes: stack, at: .max, count: 1, into: &bytes),
              !UserSpace.workerReadPrivate(0, stackBytes: stack, at: edge, count: 257, into: &bytes)
        else { Console.failure("VM worker copyin rejection") }
        UserSpace.destroy(1)
        let secondEdge = base + 2 * page - 2
        for i in 0..<4 { bytes[i] = 0xaa }
        guard UserSpace.write(secondEdge, 2, { $0[0] = 0x61; $0[1] = 0x62 }),
              !UserSpace.workerReadPrivate(0, stackBytes: stack, at: secondEdge,
                                           count: 4, into: &bytes),
              bytes[0] == 0xaa && bytes[1] == 0xaa && bytes[2] == 0xaa && bytes[3] == 0xaa,
              UserSpace.workerReadPrivate(0, stackBytes: stack, at: base + 3 * page,
                                          count: 0, into: &bytes), bytes[0] == 0xaa,
              UserSpace.populate(base + 2 * page, page, 3),
              !UserSpace.workerReadPrivate(0, stackBytes: stack, at: secondEdge,
                                           count: 4, into: &bytes),
              bytes[0] == 0xaa && bytes[1] == 0xaa && bytes[2] == 0xaa && bytes[3] == 0xaa,
              !UserSpace.workerReadPrivate(0, stackBytes: stack, at: base + 2 * page,
                                           count: 1, into: &bytes),
              UserSpace.read(base + 2 * page, 1, { $0[0] }) == 0,
              UserSpace.workerReadPrivate(0, stackBytes: stack, at: secondEdge,
                                          count: 4, into: &bytes),
              bytes[0] == 0x61 && bytes[1] == 0x62 && bytes[2] == 0 && bytes[3] == 0,
              UserSpace.workerReadPrivate(0, stackBytes: stack, at: base + 2 * page,
                                          count: 1, into: &bytes), bytes[0] == 0,
              UserSpace.change(base, 3 * page, nil), UserSpace.availableFrames == initial
        else { Console.failure("VM worker deferred zero") }
        var shared = UserSpace.SharedPages()
        guard shared.resize(1),
              shared.map(base, start: 0, count: 1, prot: 3, writable: true, shared: true),
              !UserSpace.workerReadPrivate(0, stackBytes: stack, at: base, count: 1, into: &bytes)
        else { Console.failure("VM worker shared fallback") }
        UserSpace.detachShared(base, length: page)
        shared.destroy()
        guard UserSpace.availableFrames == initial else { Console.failure("VM worker copyin cleanup") }
    }

    private static func workerCopyout(initial: Int) {
        let base = AnonymousMemory.lowerBound, page: UInt64 = 4096
        let edge = base + page - 2
        let stack = UInt64(InitialStack.maximumBytes)
        var source = InlineArray<256, UInt8>(repeating: 0)
        source[0] = 0x31; source[1] = 0x32; source[2] = 0x33; source[3] = 0x34
        guard UserSpace.populate(base, page, 3),
              UserSpace.write(edge, 2, { $0[0] = 0xa5; $0[1] = 0xa5 }),
              !UserSpace.workerWritePrivate(0, stackBytes: stack, at: edge,
                                            from: source.span.extracting(0..<4)),
              UserSpace.read(edge, 2, { $0[0] == 0xa5 && $0[1] == 0xa5 }) == true,
              UserSpace.workerWritePrivate(0, stackBytes: stack, at: base + 3 * page,
                                           from: source.span.extracting(0..<0)),
              UserSpace.populate(base + page, page, 3),
              UserSpace.write(edge + 2, 2, { $0[0] = 0xa5; $0[1] = 0xa5 }),
              UserSpace.workerWritePrivate(0, stackBytes: stack, at: edge,
                                           from: source.span.extracting(0..<4)),
              UserSpace.read(edge, 4, { $0[0] == 0x31 && $0[1] == 0x32 &&
                                        $0[2] == 0x33 && $0[3] == 0x34 }) == true
        else { Console.failure("VM worker copyout pages") }
        source[0] = 0xee
        guard UserSpace.change(base + page, page, 0),
              !UserSpace.workerWritePrivate(0, stackBytes: stack, at: edge,
                                            from: source.span.extracting(0..<4)),
              UserSpace.read(edge, 2, { $0[0] == 0x31 && $0[1] == 0x32 }) == true,
              UserSpace.change(base, 2 * page, nil), UserSpace.availableFrames == initial
        else { Console.failure("VM worker copyout atomic failure") }
        guard UserSpace.populate(base, page, 3),
              UserSpace.write(base, 1, { $0[0] = 0x11 }),
              UserSpace.clone(into: 1),
              !UserSpace.workerWritePrivate(0, stackBytes: stack, at: base,
                                            from: source.span.extracting(0..<1)),
              !UserSpace.workerWritePrivate(1, stackBytes: stack, at: base,
                                            from: source.span.extracting(0..<1))
        else { Console.failure("VM worker copyout COW fallback") }
        UserSpace.activate(1)
        guard UserSpace.write(base, 1, { $0[0] = 0x22 }) else { Console.failure("VM worker copyout split") }
        UserSpace.activate(0)
        guard UserSpace.workerWritePrivate(1, stackBytes: stack, at: base,
                                           from: source.span.extracting(0..<1)),
              UserSpace.read(base, 1, { $0[0] }) == 0x11 else { Console.failure("VM worker copyout isolation") }
        UserSpace.activate(1)
        guard UserSpace.read(base, 1, { $0[0] }) == 0xee else { Console.failure("VM worker copyout child") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.change(base, page, nil), UserSpace.availableFrames == initial
        else { Console.failure("VM worker copyout COW cleanup") }
        var shared = UserSpace.SharedPages()
        guard shared.resize(1),
              shared.map(base, start: 0, count: 1, prot: 3, writable: true, shared: true),
              !UserSpace.workerWritePrivate(0, stackBytes: stack, at: base,
                                            from: source.span.extracting(0..<1)),
              UserSpace.read(base, 1, { $0[0] }) == 0
        else { Console.failure("VM worker copyout shared fallback") }
        UserSpace.detachShared(base, length: page)
        shared.destroy()
        let stackPage = UserSpace.vmMapWorkerStackPage()
        guard UserSpace.workerWritePrivate(0, stackBytes: stack, at: stackPage + 7,
                                           from: source.span.extracting(0..<1)),
              UserSpace.read(stackPage + 7, 1, { $0[0] }) == 0xee,
              UserSpace.change(stackPage, page, nil, stack: true),
              UserSpace.availableFrames == initial
        else { Console.failure("VM worker copyout stack cleanup") }
    }

    private static func workerPageCopy(initial: Int) {
        let base = AnonymousMemory.lowerBound + 8 * 4096
        let page: UInt64 = 4096
        let edge = base + page - 512
        let stack = UInt64(InitialStack.maximumBytes)
        var source = InlineArray<1024, UInt8>(repeating: 0)
        for i in 0..<source.count { source[i] = UInt8(truncatingIfNeeded: i) }
        var output = InlineArray<1024, UInt8>(repeating: 0xa5)
        guard UserSpace.populate(base, 2 * page, 3),
              UserSpace.write(edge, 1024, { bytes in
                  for i in 0..<bytes.count { bytes[i] = 0x55 }
              }),
              UserSpace.workerWritePrivatePage(0, stackBytes: stack, at: edge,
                                               from: source.span)
        else { Console.failure("VM worker page setup") }
        let copied: Bool
        do {
            var bytes = output.mutableSpan
            copied = UserSpace.workerReadPrivatePage(0, stackBytes: stack, at: edge,
                                                     into: &bytes)
        }
        guard copied else { Console.failure("VM worker page copyin") }
        for i in 0..<source.count where output[i] != source[i] {
            Console.failure("VM worker page contents")
        }

        // The second page must be valid before either half of copyout or
        // copyin can change the first half. A protected page is a fallback
        // to the BSP's ordinary fault/protection path.
        let replacement = InlineArray<1024, UInt8>(repeating: 0xee)
        guard UserSpace.change(base + page, page, 0),
              !UserSpace.workerWritePrivatePage(0, stackBytes: stack, at: edge,
                                                from: replacement.span),
              UserSpace.read(edge, 512, { bytes in
                  for i in 0..<bytes.count where bytes[i] != source[i] { return false }
                  return true
              }) == true
        else { Console.failure("VM worker page partial copyout") }
        var rejected = InlineArray<1024, UInt8>(repeating: 0xa5)
        let failed: Bool
        do {
            var bytes = rejected.mutableSpan
            failed = !UserSpace.workerReadPrivatePage(0, stackBytes: stack, at: edge,
                                                      into: &bytes)
        }
        guard failed else { Console.failure("VM worker page protected copyin") }
        for i in 0..<rejected.count where rejected[i] != 0xa5 {
            Console.failure("VM worker page partial copyin")
        }

        // The page-sized API must reject one extra byte before visiting any
        // leaf. The smaller legacy helper retains its 256-byte contract.
        guard UserSpace.change(base + page, page, 3) else {
            Console.failure("VM worker page restore")
        }
        var tooLarge = InlineArray<4097, UInt8>(repeating: 0x7d)
        let oversizedRead: Bool
        do {
            var bytes = tooLarge.mutableSpan
            oversizedRead = !UserSpace.workerReadPrivatePage(0, stackBytes: stack,
                                                            at: base, into: &bytes)
        }
        guard oversizedRead,
              !UserSpace.workerWritePrivatePage(0, stackBytes: stack, at: base,
                                                from: tooLarge.span),
              UserSpace.change(base, 2 * page, nil),
              UserSpace.availableFrames == initial
        else { Console.failure("VM worker page bounds or cleanup") }
        for i in 0..<tooLarge.count where tooLarge[i] != 0x7d {
            Console.failure("VM worker oversized copyin mutated output")
        }

        // A reserved anonymous page still backed by the global zero page
        // needs the BSP's normal demand-zero fault before either worker API
        // can read or write its physical frame.
        guard UserSpace.populate(base, page, 3) else { Console.failure("VM worker zero setup") }
        var one = InlineArray<1, UInt8>(repeating: 0xa5)
        let pendingRead: Bool
        do {
            var bytes = one.mutableSpan
            pendingRead = UserSpace.workerReadPrivatePage(0, stackBytes: stack,
                                                         at: base, into: &bytes)
        }
        guard !pendingRead, one[0] == 0xa5,
              !UserSpace.workerWritePrivatePage(0, stackBytes: stack, at: base,
                                                from: replacement.span.extracting(0..<1)),
              UserSpace.read(base, 1, { $0[0] }) == 0
        else { Console.failure("VM worker pending zero fallback") }
        let residentRead: Bool
        do {
            var bytes = one.mutableSpan
            residentRead = UserSpace.workerReadPrivatePage(0, stackBytes: stack,
                                                          at: base, into: &bytes)
        }
        guard residentRead, one[0] == 0,
              UserSpace.workerWritePrivatePage(0, stackBytes: stack, at: base,
                                               from: replacement.span.extracting(0..<1)),
              UserSpace.read(base, 1, { $0[0] }) == 0xee,
              UserSpace.change(base, page, nil),
              UserSpace.availableFrames == initial
        else { Console.failure("VM worker resident zero page") }
    }

    private static func residency(initial: Int) {
        let base = AnonymousMemory.highStart
        let page: UInt64 = 4096
        let vector = base + 6 * page
        func check(_ expected: UInt8) -> Bool {
            guard case .value(0) = UserSpace.queryMapping(base, 6 * page, flags: 0, vector: vector) else { return false }
            return UserSpace.read(vector, 6) { bytes in
                for i in 0..<6 where bytes[i] != (expected >> i) & 1 { return false }
                return true
            } == true
        }
        guard UserSpace.populate(base, 4 * page, 3),
              UserSpace.populate(base + 4 * page, page, 1),
              UserSpace.populate(base + 5 * page, page, 0),
              UserSpace.populate(vector, page, 3), check(0),
              UserSpace.accessible(base, page, writing: true), check(0),
              UserSpace.read(base, 1, { $0[0] }) == 0, check(1),
              UserSpace.write(base + page, 1, { $0[0] = 9 }), check(3),
              UserSpace.change(base, 3 * page, 0), check(3),
              !UserSpace.faultZeroRead(base + 2 * page),
              UserSpace.change(base, 3 * page, 3), check(3),
              UserSpace.clone(into: 1) else { Console.failure("VM demand zero setup") }
        UserSpace.activate(1)
        guard check(3), UserSpace.faultZeroRead(base + 2 * page), check(7),
              !UserSpace.faultZeroRead(base + 2 * page),
              !UserSpace.splitWrite(base + 4 * page),
              UserSpace.faultZeroRead(base + 4 * page), check(23),
              !UserSpace.write(base + 4 * page, 1, { _ in })
        else { Console.failure("VM child zero faults") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard check(3) else { Console.failure("VM demand zero parent") }
        UserSpace.lockAll(unlocking: false)
        guard check(31), UserSpace.lockedBytes == 6 * page else { Console.failure("VM zero wiring") }
        UserSpace.lockAll(unlocking: true)
        guard case .value(0) = UserSpace.advise(base, 5 * page, behavior: 5), check(0),
              UserSpace.change(base, 7 * page, nil), UserSpace.availableFrames == initial
        else { Console.failure("VM demand zero cleanup") }
    }

    private static func sharedObject(initial: Int) {
        var pages = UserSpace.SharedPages()
        let base = AnonymousMemory.highStart
        guard pages.resize(4097), UserSpace.availableFrames == initial - 4097 - 9,
              TopMemory.wired == 4097 + 9, TopMemory.active == 0,
              !pages.resize(initial), pages.count == 4097,
              pages.map(base, start: 4095, count: 2, prot: 3, writable: true, shared: true),
              UserSpace.write(base + 4095, 2, { $0[0] = 1; $0[1] = 2 }),
              UserSpace.read(base + 4095, 2, { $0[0] == 1 && $0[1] == 2 }) == true,
              !UserSpace.change(base, 8192, nil)
        else { Console.failure("VM shared object mapping") }
        UserSpace.detachShared(base, length: 8192)
        guard pages.resize(512), UserSpace.availableFrames == initial - 513,
              pages.resize(513), UserSpace.availableFrames == initial - 515,
              pages.map(base, start: 512, count: 1, prot: 1, writable: false, shared: true),
              UserSpace.read(base, 1, { $0[0] }) == 0
        else { Console.failure("VM shared object resize") }
        UserSpace.detachShared(base, length: 4096)
        pages.destroy()
        guard UserSpace.availableFrames == initial, TopMemory.wired == 0,
              TopMemory.free == initial else { Console.failure("VM shared index leak") }
    }

    // Independently started processes share exact R/RX file pages, but
    // a writable promotion, partial page or changed byte needs its own frame.
    private static func library(initial: Int) {
        let va = AnonymousMemory.highStart, page: UInt64 = 4096
        let offset = DataVolume.offset(DataVolume.fileCount + 8)
        var data = PackagePayload()
        data.clear(offset..<(offset + 8192))
        data[offset] = 0x21
        data[offset + 8191] = 0x22
        func install(_ prot: UInt64) -> Bool {
            let length: UInt64 = prot == 5 ? page + 1 : 2 * page
            let base = prot == 5 ? va + 2 * page : va
            return data.withBytes(offset..<(offset + Int(length))) {
                UserSpace.installMapping(base, length, prot, $0, replacing: false)
            }
        }
        guard install(1), install(5), UserSpace.availableFrames == initial - 4
        else { Console.failure("VM library setup") }
        UserSpace.activate(1)
        guard install(1), install(5), UserSpace.availableFrames == initial - 5,
              !UserSpace.write(va, 1, { $0[0] = 0 }),
              UserSpace.executable(va + 2 * page),
              !UserSpace.change(va + 2 * page, page, 3),
              UserSpace.inheritZero(va + page, page), UserSpace.clone(into: 2),
              UserSpace.availableFrames == initial - 6
        else { Console.failure("VM library sharing") }
        UserSpace.activate(2)
        guard UserSpace.read(va + 8191, 1, { $0[0] }) == 0
        else { Console.failure("VM library zero") }
        UserSpace.activate(1)
        UserSpace.destroy(2)
        guard UserSpace.change(va, page, 0), UserSpace.change(va, page, 3),
              UserSpace.availableFrames == initial - 6,
              UserSpace.read(va, 1, { $0[0] }) == 0x21,
              UserSpace.write(va, 1, { $0[0] = 0xee })
        else { Console.failure("VM library promotion") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.availableFrames == initial - 4,
              UserSpace.read(va, 1, { $0[0] }) == 0x21
        else { Console.failure("VM library isolation") }
        data[offset + 8191] = 0x23
        UserSpace.activate(1)
        guard install(1), UserSpace.read(va + 8191, 1, { $0[0] }) == 0x23
        else { Console.failure("VM library mismatch") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.read(va + 8191, 1, { $0[0] }) == 0x22,
              UserSpace.change(va, page, 3), UserSpace.availableFrames == initial - 4,
              UserSpace.write(va, 1, { $0[0] = 0xaa }), UserSpace.clone(into: 1),
              UserSpace.availableFrames == initial - 5
        else { Console.failure("VM library exclusive") }
        UserSpace.destroy(1)
        UserSpace.destroy(0)
        guard UserSpace.availableFrames == initial else { Console.failure("VM library cleanup") }
        data.clear(offset..<(offset + 8192))
    }

    // libthr named semaphores occupy less than one page in tmpfs. Map
    // the same word at distinct addresses and check both alias safety
    // and that disk snapshots retain the stronger tail restriction.
    private static func temporaryTail(initial: Int) {
        let page: UInt64 = 4096
        let va = AnonymousMemory.highStart
        let alias = va + page
        let index = DataVolume.slots.upperBound + 1
        var data = PackagePayload()
        let base = PackagePayload.offset(index)
        data[base + 15] = 42
        data[base + 16] = 43
        data[base + 4095] = 44
        data[base + 4096] = 45
        guard !UserSpace.mapFile(DataVolume.fileCount, address: va, offset: 0, length: 16,
                                 size: 16, protection: 3, writable: true, volatile: false),
              UserSpace.mapFile(index, address: va, offset: 0, length: 16,
                                size: 16, protection: 3, writable: true, volatile: true),
              data[base + 15] == 42, data[base + 16] == 0, data[base + 4095] == 0,
              data[base + 4096] == 45, UserSpace.fileBusy(index),
              UserSpace.mapFile(index, address: alias, offset: 0, length: 16,
                                size: 16, protection: 1, writable: false, volatile: true),
              !UserSpace.change(alias, page, 3), !UserSpace.write(alias, 1, { $0[0] = 1 }),
              UserSpace.write(va + 4, 1, { $0[0] = 0x33 }),
              UserSpace.read(alias + 4, 1, { $0[0] }) == 0x33,
              UserSpace.temporaryWord(va + 4)?.index == index,
              UserSpace.temporaryWord(alias + 4)?.offset == 4,
              UserSpace.temporaryWord(va + 1) == nil,
              UserSpace.change(va, 2 * page, nil),
              !UserSpace.fileBusy(index), UserSpace.temporaryWord(va) == nil,
              UserSpace.availableFrames == initial
        else { Console.failure("VM tmpfs shared tail") }
        data.clear(base..<(base + 8192))
    }

    private static func privateViews(initial: Int) {
        let page: UInt64 = 4096, va = AnonymousMemory.highStart
        var data = PackagePayload()
        data.clear(0..<12288)
        guard UserSpace.mapPrivateFile(0, address: va, offset: page, length: 2 * page,
                                       size: 3 * page, protection: 3),
              UserSpace.availableFrames == initial - 2, UserSpace.fileBusy(0),
              UserSpace.temporaryWord(va) == nil, UserSpace.clone(into: 1),
              UserSpace.availableFrames == initial - 4
        else { Console.failure("VM private file setup") }
        data[4096] = 7
        guard UserSpace.read(va, 1, { $0[0] }) == 7,
              UserSpace.write(va, 1, { $0[0] = 8 }), data[4096] == 7,
              UserSpace.change(va + page, page, 0), UserSpace.change(va + page, page, 1),
              !UserSpace.write(va + page, 1, { $0[0] = 10 }),
              UserSpace.change(va + page, page, 3)
        else { Console.failure("VM private file promotion") }
        data[4096] = 9
        UserSpace.activate(1)
        guard UserSpace.read(va, 1, { $0[0] }) == 9,
              UserSpace.write(va + page, 1, { $0[0] = 11 }), data[8192] == 0
        else { Console.failure("VM private file child") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        data[8192] = 12
        guard UserSpace.availableFrames == initial - 2, UserSpace.read(va, 1, { $0[0] }) == 8,
              UserSpace.read(va + page, 1, { $0[0] }) == 12,
              UserSpace.write(va + page, 1, { $0[0] = 13 }), data[8192] == 12,
              !UserSpace.fileBusy(0), UserSpace.change(va, 2 * page, nil),
              UserSpace.availableFrames == initial
        else { Console.failure("VM private file cleanup") }
        guard UserSpace.mapPrivateFile(0, address: va, offset: page, length: page,
                                       size: 3 * page, protection: 3),
              UserSpace.clone(into: 1), UserSpace.detachPrivateViews(0), !UserSpace.fileBusy(0)
        else { Console.failure("VM private detach") }
        data[4096] = 88
        UserSpace.activate(1)
        guard UserSpace.read(va, 1, { $0[0] }) == 9, UserSpace.write(va, 1, { $0[0] = 55 })
        else { Console.failure("VM detached child") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.read(va, 1, { $0[0] }) == 9, UserSpace.change(va, page, nil),
              UserSpace.availableFrames == initial
        else { Console.failure("VM detached cleanup") }
        data.clear(0..<12288)
    }

    // A mapped WAL index may move to an overlapping run while its
    // second block also has a read-only alias in a forked process.
    private static func mappedGrowth(initial: Int) {
        let block = UInt64(DataVolume.slotBytes)
        let va = AnonymousMemory.highStart, readOnly = va + 2 * block
        let first = 8, index = DataVolume.fileCount + first
        var data = PackagePayload()
        let base = DataVolume.offset(index)
        data.clear(base..<(base + Int(3 * block)))
        guard UserSpace.mapFile(index, address: va, offset: 0, length: 2 * block,
                                size: 2 * block, protection: 3, writable: true, volatile: false),
              UserSpace.mapFile(index, address: readOnly, offset: block, length: 4096,
                                size: 2 * block, protection: 1, writable: false, volatile: false),
              UserSpace.write(va, 1, { $0[0] = 0x31 }),
              UserSpace.write(va + block, 1, { $0[0] = 0x32 }),
              UserSpace.read(readOnly, 1, { $0[0] }) == 0x32,
              UserSpace.clone(into: 1), UserSpace.change(va + block, 4096, 0)
        else { Console.failure("VM mapped growth setup") }
        data.move(first, to: first + 1, size: Int(2 * block))
        UserSpace.moveFileViews(from: first, to: first + 1, blocks: 2)
        data[base] = 0xff
        guard !UserSpace.fileBusy(index), UserSpace.fileBusy(index + 1), UserSpace.fileBusy(index + 2),
              !UserSpace.accessible(va + block, 1), UserSpace.change(va + block, 4096, 3),
              UserSpace.read(va, 1, { $0[0] }) == 0x31,
              UserSpace.read(va + block, 1, { $0[0] }) == 0x32,
              !UserSpace.write(readOnly, 1, { $0[0] = 0 }),
              UserSpace.write(va + block, 1, { $0[0] = 0x33 })
        else { Console.failure("VM mapped growth active aliases") }
        UserSpace.activate(1)
        guard UserSpace.read(readOnly, 1, { $0[0] }) == 0x33,
              !UserSpace.change(readOnly, 4096, 3),
              UserSpace.write(va, 1, { $0[0] = 0x34 }),
              data[base + Int(block)] == 0x34 && data[base] == 0xff
        else { Console.failure("VM mapped growth inactive aliases") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.read(va, 1, { $0[0] }) == 0x34,
              UserSpace.change(va, 2 * block + 4096, nil), UserSpace.availableFrames == initial
        else { Console.failure("VM mapped growth cleanup") }
        // Compaction must carry pending writes even after the final
        // view has closed, including a move to overlapping blocks.
        UserSpace.moveFileViews(from: first + 1, to: first, blocks: 2)
        guard UserSpace.needsFileSync(index), UserSpace.needsFileSync(index + 1)
        else { Console.failure("VM relocated dirty blocks") }
        for i in index...(index + 2) {
            _ = UserSpace.needsFileSync(i)
            guard !UserSpace.fileBusy(i), !UserSpace.needsFileSync(i)
            else { Console.failure("VM mapped growth leaked alias") }
        }
    }

    private static func vmCall(_ process: inout Process, _ number: UInt64, _ address: UInt64,
                               _ size: UInt64, _ prot: UInt64 = 0, _ flags: UInt64 = 0) -> ResultCode {
        var r = UserFrame()
        r.x8 = number
        r.x0 = address
        r.x1 = size
        r.x2 = prot
        r.x3 = flags
        r.x4 = .max
        return process.dispatch(r)
    }

    private static func codeCache(initial: Int) {
        var p = Process(path: "/vm")
        let page: UInt64 = 4096, extent: UInt64 = 1 << 30
        guard case .error = vmCall(&p, 477, 0, 16 * page, 0x30007, 0x1002),
              case .value(let cache) = vmCall(&p, 477, 0, 16 * page, 0x70007, 0x1002),
              case .value(0) = vmCall(&p, 74, cache, 16 * page, 7),
              !UserSpace.executable(cache), UserSpace.write(cache, 1, { $0[0] = 42 }),
              UserSpace.codeFault(cache, writing: false), UserSpace.executable(cache),
              case .value(0) = vmCall(&p, 74, cache, 16 * page, 7),
              UserSpace.executable(cache), !UserSpace.executable(cache + page),
              case .value(0) = vmCall(&p, 74, cache + page, page, 1),
              case .error = vmCall(&p, 74, cache, 16 * page, 7),
              UserSpace.executable(cache), !UserSpace.codeFault(cache + page, writing: false),
              case .value(0) = vmCall(&p, 73, cache, 16 * page),
              UserSpace.availableFrames == initial
        else { Console.failure("VM code cache PROT_MAX") }
        guard case .value(let base) = vmCall(&p, 477, 0, extent, 0, 0x1002),
              case .value(base) = vmCall(&p, 477, base, 16 * page, 7, 0x1012),
              !UserSpace.executable(base),
              UserSpace.write(base, 1, { $0[0] = 17 }),
              UserSpace.codeFault(base, writing: false), UserSpace.executable(base),
              !UserSpace.codeFault(base, writing: false),
              UserSpace.clone(into: 1)
        else { Console.failure("VM code cache mapping") }
        UserSpace.activate(1)
        guard UserSpace.executable(base), UserSpace.codeFault(base, writing: true),
              !UserSpace.executable(base), UserSpace.write(base, 1, { $0[0] = 19 }),
              UserSpace.codeFault(base, writing: false), UserSpace.executable(base),
              UserSpace.read(base, 1, { $0[0] }) == 19
        else { Console.failure("VM code cache child") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.read(base, 1, { $0[0] }) == 17, UserSpace.executable(base),
              UserSpace.write(base, 1, { $0[0] = 23 }), !UserSpace.executable(base),
              UserSpace.codeFault(base, writing: false),
              case .value(0) = vmCall(&p, 74, base, page, 1),
              !UserSpace.codeFault(base, writing: false), !UserSpace.codeFault(base, writing: true),
              !UserSpace.write(base, 1, { $0[0] = 25 }),
              case .value(0) = vmCall(&p, 73, base, extent),
              !UserSpace.codeFault(base, writing: true), UserSpace.availableFrames == initial
        else { Console.failure("VM code cache protection and cleanup") }
    }

    // Drive the actual mmap path. A large private heap, libthr stack,
    // guards and sparse reservations must be independently addressable.
    private static func extended(initial: Int) {
        var process = Process(path: "/vm")
        let start = AnonymousMemory.extendedStart
        let end = AnonymousMemory.extendedEnd
        let page: UInt64 = 4096, block: UInt64 = 2 << 20, size: UInt64 = 648 << 20
        let edge = start + block - 1
        guard case .value(let heap) = vmCall(&process, 477, 0, size, 3, 0x1e00_1002),
              heap == start, UserSpace.availableFrames == initial - Int(size / page),
              UserSpace.write(edge, 2, { $0[0] = 1; $0[1] = 2 }),
              UserSpace.write(start + size - 1, 1, { $0[0] = 3 }),
              case .error(22) = vmCall(&process, 477, start, page, 3, 0x5012),
              case .error(22) = vmCall(&process, 477, start + size + 1, page, 3, 0x5012),
              case .error(22) = vmCall(&process, 477, 0, page, 3, 0x4000_1002),
              case .error = vmCall(&process, 477, end - page, page * 2, 3, 0x5012),
              !UserSpace.accessible(end - 1, 2), !UserSpace.accessible(start - 1, 2),
              !UserSpace.addressRange(start, .max), !UserSpace.addressRange(end, 1),
              case .value(let stack) = vmCall(&process, 477, 0, block + page, 3, 0x1500_1402),
              stack == start + size, case .value = vmCall(&process, 74, stack, page, 0),
              !UserSpace.accessible(stack, 1), UserSpace.accessible(stack + page, block, writing: true),
              case .value = vmCall(&process, 477, end - page, page, 0, 0x6010),
              case .value = vmCall(&process, 74, end - page, page, 3),
              !UserSpace.accessible(end - page, 1),
              case .value = vmCall(&process, 477, end - page, page, 3, 0x1012),
              UserSpace.write(end - 1, 1, { $0[0] = 7 }), UserSpace.inheritZero(end - page, page),
              case .value = vmCall(&process, 74, start + block, page, 5),
              UserSpace.executable(start + block), !UserSpace.write(edge, 2, { _ in }),
              case .value = UserSpace.lock(start, page, limit: page),
              UserSpace.lockedBytes == page, UserSpace.clone(into: 63)
        else { Console.failure("VM extended mmap") }
        UserSpace.activate(63)
        guard UserSpace.lockedBytes == 0, !UserSpace.accessible(stack, 1),
              UserSpace.executable(start + block), UserSpace.read(end - 1, 1, { $0[0] }) == 0,
              UserSpace.change(start + block, page, 3),
              UserSpace.write(edge, 2, { $0[0] = 9; $0[1] = 8 }),
              UserSpace.read(start + size - 1, 1, { $0[0] }) == 3,
              UserSpace.change(start + block, block, nil),
              !UserSpace.accessible(start + block, 1), UserSpace.accessible(start + 2 * block, 1),
              !UserSpace.change(start, 3 * block, 3),
              UserSpace.change(start, 3 * block, nil), !UserSpace.accessible(start, 1),
              !UserSpace.accessible(start + 2 * block, 1)
        else { Console.failure("VM extended fork") }
        UserSpace.activate(0)
        UserSpace.destroy(63)
        guard UserSpace.lockedBytes == page, UserSpace.read(end - 1, 1, { $0[0] }) == 7,
              UserSpace.read(edge, 2, { $0[0] == 1 && $0[1] == 2 }) == true,
              UserSpace.executable(start + block),
              case .value = vmCall(&process, 73, heap, size),
              case .value = vmCall(&process, 73, stack, block + page),
              case .value = vmCall(&process, 73, end - page, page),
              process.memory.resident == 0, process.memory.virtual == 0,
              UserSpace.lockedBytes == 0, UserSpace.availableFrames == initial
        else { Console.failure("VM extended release") }

        // Exhaust only the shared pair pool. A failed fork must leave the
        // target empty, the low arena and sparse table quota still usable.
        let span: UInt64 = 384 << 20
        guard !UserSpace.installExtended(start, 2 << 30, 3),
              UserSpace.installExtended(start, span, 0)
        else { Console.failure("VM extended rollback") }
        for i in 1...7 {
            guard UserSpace.clone(into: i) else { Console.failure("VM extended pair leak") }
        }
        guard !UserSpace.clone(into: 8), !UserSpace.installExtended(end - page, page, 3),
              case .value(let low) = vmCall(&process, 477, 0, block, 3, 0x1002), low < UserSpace.end,
              case .value = vmCall(&process, 73, low, block),
              case .value(let sparse) = vmCall(&process, 477, 0, 1 << 30, 0, 0x1002),
              sparse == AnonymousMemory.sparseStart,
              case .value(let aligned) = vmCall(&process, 477, 0, 1 << 30, 0, 0x2100_1002),
              aligned == sparse + (8 << 30),
              case .value = vmCall(&process, 73, aligned, 1 << 30),
              case .value = vmCall(&process, 74, sparse, page, 3),
              UserSpace.write(sparse, 1, { $0[0] = 42 }),
              case .value = vmCall(&process, 73, sparse, 1 << 30),
              UserSpace.change(start, span, nil)
        else { Console.failure("VM extended fallback") }
        UserSpace.activate(8)
        guard UserSpace.firstExtendedMapping(start, end) == end else { Console.failure("VM partial fork") }
        UserSpace.activate(0)
        for i in 1...7 { UserSpace.destroy(i) }
        guard UserSpace.installExtended(start, block, 3),
              UserSpace.read(start, 1, { $0[0] }) == 0, UserSpace.change(start, block, nil),
              process.memory.resident == 0, process.memory.virtual == 0,
              UserSpace.availableFrames == initial else { Console.failure("VM extended reuse") }
        // A lone touched page in a high slice must be reclaimable under
        // pressure. Its next alias may be active or owned by a sleeper.
        let budget = UInt64(initial) * page
        guard UserSpace.installExtended(start, budget, 3),
              UserSpace.write(start, 1, { $0[0] = 0x7d }), UserSpace.availableFrames == 0
        else { Console.failure("VM extended pressure") }
        #if arch(x86_64)
        guard !UserSpace.reserveProcess(63) else { Console.failure("VM exhausted tables") }
        #endif
        guard case .value = UserSpace.swap(enabling: true),
              UserSpace.installExtended(start + budget, page, 3),
              SwapDevice.used == 1, UserSpace.read(start, 1, { $0[0] }) == 0x7d,
              UserSpace.change(start + budget, page, nil),
              case .value = UserSpace.swap(enabling: false, force: true),
              UserSpace.read(start, 1, { $0[0] }) == 0x7d,
              UserSpace.change(start, budget, nil), UserSpace.availableFrames == initial
        else { Console.failure("VM extended reclaim") }
        Console.write("VM checked extended mmap\n")
    }

    // Exercise a 16 GiB reservation without backing the unused part.
    // The low hole must remain unreachable after its leaf tables are reused.
    private static func sparse(initial: Int) {
        var arena = AnonymousMemory()
        let page: UInt64 = 4096
        let size: UInt64 = 16 << 30
        let gap: UInt64 = 0x0800_0000
        guard let base = arena.reserveSparse(size, flags: 0x1002),
              let whole = arena.sparseRange(base, size),
              !UserSpace.prepareSparse(whole),
              !UserSpace.accessible(base, 1), UserSpace.availableFrames == initial
        else { Console.failure("VM sparse reservation") }
        UserSpace.hideSparse(whole)
        let last = base + size - page
        let code = base + (2 << 20) - page
        // This request fits the table budget exactly, but not the frame
        // budget. A later commit at the other end still needs a free slot.
        let low = AnonymousMemory.highStart
        let pressure: UInt64 = 576 << 20
        guard UserSpace.populate(low, pressure, 3),
              UserSpace.clone(into: 1), UserSpace.clone(into: 2),
              !UserSpace.prepareSparse(base..<(base + (256 << 20)))
        else { Console.failure("VM sparse frame pressure") }
        UserSpace.destroy(1)
        UserSpace.destroy(2)
        guard UserSpace.change(low, pressure, nil), UserSpace.availableFrames == initial
        else { Console.failure("VM sparse pressure cleanup") }
        guard let first = arena.sparseRange(base, page),
              let pair = arena.sparseRange(code, 2 * page),
              let final = arena.sparseRange(last, page),
              UserSpace.prepareSparse(first), UserSpace.prepareSparse(final),
              UserSpace.prepareSparse(pair),
              UserSpace.installMapping(base, page, 3, nil, replacing: true),
              UserSpace.change(last, page, 3),
              UserSpace.write(base, 1, { $0[0] = 0x55 }),
              UserSpace.write(last, 1, { $0[0] = 0x66 }),
              !UserSpace.installMapping(code, 2 * page, 7, nil, replacing: true),
              UserSpace.installMapping(code, 2 * page, 5, nil, replacing: true),
              UserSpace.executable(code), !UserSpace.accessible(code, 1, writing: true),
              UserSpace.change(code, 2 * page, 3), !UserSpace.executable(code),
              UserSpace.write(code + page - 1, 2, { $0[0] = 12; $0[1] = 13 }),
              UserSpace.change(code, 2 * page, 5),
              UserSpace.read(code + page - 1, 2, { $0[0] == 12 && $0[1] == 13 }) == true,
              UserSpace.executable(code + page), UserSpace.availableFrames == initial - 4
        else { Console.failure("VM sparse crossing") }
        guard !UserSpace.accessible(gap, 1), !UserSpace.executable(gap + code - base),
              !UserSpace.change(gap, page, 3), !UserSpace.splitWrite(gap),
              case .error = UserSpace.lock(gap, page, limit: .max),
              case .error = UserSpace.advise(gap, page, behavior: 5),
              case .error = UserSpace.queryMapping(gap, page, flags: 0, vector: nil),
              UserSpace.read(base, 1, { $0[0] }) == 0x55,
              !UserSpace.prepareSparse(whole), UserSpace.availableFrames == initial - 4,
              UserSpace.clone(into: 1), UserSpace.availableFrames == initial - 8
        else { Console.failure("VM sparse isolation") }
        UserSpace.activate(1)
        guard UserSpace.splitWrite(base), UserSpace.write(base, 1, { $0[0] = 42 }),
              UserSpace.read(last, 1, { $0[0] }) == 0x66,
              !UserSpace.splitWrite(code), UserSpace.executable(code)
        else { Console.failure("VM sparse fork") }
        UserSpace.lockAll(unlocking: false)
        guard UserSpace.lockedBytes == 4 * page, !UserSpace.splitWrite(last),
              UserSpace.write(last, 1, { $0[0] = 7 })
        else { Console.failure("VM sparse wiring") }
        UserSpace.lockAll(unlocking: true)
        UserSpace.hideSparse(whole)
        guard !UserSpace.accessible(base, 1), !UserSpace.executable(code),
              UserSpace.change(base, page, 3), UserSpace.read(base, 1, { $0[0] }) == 42,
              UserSpace.resetSparse(whole) == 4 * page, UserSpace.availableFrames == initial - 4
        else { Console.failure("VM sparse hide") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.read(base, 1, { $0[0] }) == 0x55,
              UserSpace.read(last, 1, { $0[0] }) == 0x66,
              arena.releaseSparse(pair), UserSpace.resetSparse(pair) == 2 * page,
              !UserSpace.executable(code), arena.sparseRange(code, page) == nil,
              arena.sparseRange(base, page) != nil, arena.sparseRange(last, page) != nil,
              UserSpace.read(base, 1, { $0[0] }) == 0x55,
              UserSpace.resetSparse(first) == page, UserSpace.resetSparse(final) == page,
              UserSpace.availableFrames == initial
        else { Console.failure("VM sparse release") }
    }
    #endif

    #if XFCE
    static func run() {
        let initial = UserSpace.availableFrames
        swap(base: AnonymousMemory.highStart, initial: initial)
        text(base: AnonymousMemory.highStart, initial: initial)
        #if PACKAGES
        workerCopyin(initial: initial)
        workerCopyout(initial: initial)
        workerPageCopy(initial: initial)
        residency(initial: initial)
        sharedObject(initial: initial)
        library(initial: initial)
        temporaryTail(initial: initial)
        privateViews(initial: initial)
        mappedGrowth(initial: initial)
        sparse(initial: initial)
        codeCache(initial: initial)
        extended(initial: initial)
        let first = AnonymousMemory.highStart
        let length: UInt64 = 192 << 20
        let last = first + length - 1
        var arena = AnonymousMemory()
        guard !UserSpace.populate(first - 4096, 8192, 3),
              !UserSpace.accessible(first - 1, 1),
              arena.allocate(hint: 0, length: length, protection: 3, flags: 0x1002,
                             descriptor: .max, offset: 0) == first,
              UserSpace.populate(first, length, 3),
              UserSpace.write(first, 1, { $0[0] = 42 }),
              UserSpace.write(last, 1, { $0[0] = 1 }),
              UserSpace.clone(into: 31) else { Console.failure("VM package arena") }
        UserSpace.activate(31)
        guard UserSpace.read(first, 1, { $0[0] }) == 42,
              UserSpace.write(last, 1, { $0[0] = 2 }),
              UserSpace.read(last, 1, { $0[0] }) == 2
        else { Console.failure("VM package fork") }
        UserSpace.activate(0)
        UserSpace.destroy(31)
        guard UserSpace.read(last, 1, { $0[0] }) == 1,
              UserSpace.change(first, length, nil), UserSpace.availableFrames == initial
        else { Console.failure("VM package cleanup") }
        #endif
        let page = UserSpace.end - 4096
        // The final leaf exercises the end of each table, including both
        // sides of the reserved DMA region and the last PID.
        #if PACKAGES
        let count = 64
        #else
        let count = 32
        #endif
        #if PACKAGES && arch(x86_64)
        let tableFrames = (count - 32) * 1024
        // Occupy the first run and offer its physical range alongside
        // another candidate. A failed search must not consume any credits.
        let firstRun: UInt64 = 1 << 32, lastRun: UInt64 = 1 << 63
        guard UserSpace.reserveProcess(32),
              UserSpace.firstAvailableTableSlot(firstRun) == nil,
              UserSpace.firstAvailableTableSlot(firstRun | lastRun) == 63,
              UserSpace.availableFrames == initial - 1024,
              UserSpace.reserveProcess(63) else { Console.failure("VM busy table run") }
        UserSpace.activate(63)
        UserSpace.resetProcess(63)
        guard UserSpace.firstAvailableTableSlot(firstRun | lastRun) == nil,
              UserSpace.availableFrames == initial - 2048 else { Console.failure("VM table reset") }
        UserSpace.destroy(63)
        UserSpace.destroy(63)
        UserSpace.destroy(32)
        guard UserSpace.firstAvailableTableSlot(firstRun | lastRun) == 32,
              UserSpace.availableFrames == initial else { Console.failure("VM table reuse") }
        #else
        let tableFrames = 0
        #endif
        guard UserSpace.pidMax == count, ProcessResources().processLimit == count,
              UserSpace.populate(page, 4096, 3),
              UserSpace.write(page, 1, { $0[0] = 0xaa }) else { Console.failure("VM slot setup") }
        for i in 1..<count {
            guard UserSpace.clone(into: i) else { Console.failure("VM slot clone") }
        }
        for i in 0..<count {
            UserSpace.activate(i)
            guard UserSpace.availableFrames == initial - count - tableFrames,
                  UserSpace.read(page, 1, { $0[0] }) == 0xaa,
                  UserSpace.write(page, 1, { $0[0] = UInt8(i) })
            else { Console.failure("VM slot split") }
        }
        for i in 0..<count {
            UserSpace.activate(i)
            guard UserSpace.read(page, 1, { $0[0] }) == UInt8(i)
            else { Console.failure("VM slot isolation") }
        }
        UserSpace.activate(0)
        for i in 0..<count { UserSpace.destroy(i) }
        guard UserSpace.availableFrames == initial else { Console.failure("VM slot cleanup") }
        #if PACKAGES
        Console.write("VM checked 64 process slots\n")
        #else
        Console.write("VM checked 32 process slots\n")
        #endif
        Console.write("VM checks passed\n")
    }
    #else
    static func run() {
        let page: UInt64 = 4096
        let base = AnonymousMemory.lowerBound
        let size = AnonymousMemory.upperBound - base
        let data = base + page
        let code = data + page
        let extra = code + page
        let initial = UserSpace.availableFrames
        var arena = AnonymousMemory()
        func place(_ length: UInt64, flags: UInt64 = 0x1002) -> UInt64? {
            arena.allocate(hint: 0, length: length, protection: 0, flags: flags,
                           descriptor: .max, offset: 0)
        }

        // A full-arena guard exhausts virtual space without consuming RAM.
        guard place(size, flags: 0x2000) == base, UserSpace.reserveGuard(base, size),
              place(page) == nil, arena.error == 12, !UserSpace.reserveGuard(base, page),
              UserSpace.change(base, 4 * page, 3), !UserSpace.accessible(base, 1),
              UserSpace.availableFrames == initial else { Console.failure("VM guard") }

        // A file segment cannot overwrite a committed page. PROT_NONE
        // on a new anonymous mapping costs no frames until first use.
        let payload: InlineArray<2, UInt8> = [0x41, 0x09]
        guard UserSpace.installMapping(data, page, 3, nil, replacing: true),
              !UserSpace.installMapping(base, 2 * page, 3, payload.span, replacing: true),
              UserSpace.installMapping(code, page, 5, payload.span, replacing: true),
              UserSpace.change(extra, page, nil), place(1) == extra,
              UserSpace.populate(extra, page, 0), UserSpace.availableFrames == initial - 2,
              !UserSpace.accessible(extra, 1), !UserSpace.splitWrite(extra),
              UserSpace.clone(into: 1), UserSpace.availableFrames == initial - 3
        else { Console.failure("VM uncommitted fork") }
        UserSpace.destroy(1)
        // A JIT can commit RX pages, write through a private RW mapping,
        // publish them, then decommit with MAP_FIXED. Never overwrite
        // file text or partially discard a range on a failed preflight.
        var removed: UInt64 = 0
        guard UserSpace.installMapping(extra, page, 5, nil, replacing: true),
              UserSpace.executable(extra), !UserSpace.accessible(extra, 1, writing: true),
              UserSpace.change(extra, page, 3), !UserSpace.executable(extra),
              UserSpace.write(extra, 1, { $0[0] = 0x77 }),
              UserSpace.change(extra, page, 5), UserSpace.executable(extra),
              !UserSpace.installMapping(extra, page, 7, nil, replacing: true),
              !UserSpace.installMapping(code, page * 2, 0, nil, replacing: true),
              UserSpace.executable(extra), UserSpace.read(extra, 1, { $0[0] }) == 0x77,
              UserSpace.change(extra, page, 0), UserSpace.availableFrames == initial - 3,
              UserSpace.installMapping(extra, page, 0, nil, replacing: true, removed: { removed += $0 }),
              removed == page, UserSpace.availableFrames == initial - 2,
              UserSpace.change(extra, page, 5), UserSpace.executable(extra),
              UserSpace.read(extra, 1, { $0[0] }) == 0,
              UserSpace.installMapping(extra, page, 3, nil, replacing: true, removed: { removed += $0 }),
              removed == 2 * page, UserSpace.availableFrames == initial - 3
        else { Console.failure("VM overlay") }
        guard Scheduler.checkThreadOwnership() else { Console.failure("scheduler thread ownership") }
        guard Scheduler.checkClockFailure(data) else { Console.failure("VM failed clock wait") }

        // Unmapping drops both the data and its zero-on-fork policy.
        guard UserSpace.change(extra, page, 3), UserSpace.write(extra, 1, { $0[0] = 0x7a }),
              UserSpace.inheritZero(extra, page), UserSpace.change(extra, page, nil),
              place(page) == extra, UserSpace.populate(extra, page, 3),
              UserSpace.read(extra, 1, { $0[0] }) == 0,
              UserSpace.write(extra, 1, { $0[0] = 0x22 })
        else { Console.failure("VM reuse") }

        // A runtime may publish private scratch memory as code. RWX and
        // making the original image writable must still fail atomically.
        guard !UserSpace.change(code, page, 3), UserSpace.change(code, page, 0),
              !UserSpace.accessible(code, 1), !UserSpace.change(code, page, 3),
              UserSpace.change(code, page, 5), UserSpace.read(code, 1, { $0[0] }) == 0x41,
              !UserSpace.change(data, page, 7), UserSpace.change(data, page, 5),
              UserSpace.executable(data), !UserSpace.write(data, 1, { $0[0] = 0 }),
              !UserSpace.change(data, 2 * page, 3), UserSpace.executable(data),
              UserSpace.change(data, page, 3), !UserSpace.executable(data),
              !UserSpace.accessible(code, 1, writing: true),
              UserSpace.write(data, 1, { $0[0] = 0x74 })
        else { Console.failure("VM permissions") }

        guard UserSpace.inheritZero(data, page), !UserSpace.inheritZero(base, page),
              !UserSpace.inheritZero(code, page), UserSpace.change(data, page, 0),
              UserSpace.clone(into: 1) else { Console.failure("VM clone") }
        // Parent copyout must split the alias as well as the user PTE.
        guard UserSpace.write(extra, 1, { $0[0] = 0x33 }),
              !UserSpace.splitWrite(code), !UserSpace.splitWrite(data),
              !UserSpace.splitWrite(extra), !UserSpace.splitWrite(.max),
              UserSpace.availableFrames == initial - 5
        else { Console.failure("VM parent copyout") }
        UserSpace.activate(1)
        guard UserSpace.occupied(base), !UserSpace.accessible(base, 1),
              UserSpace.availableFrames == initial - 5, !UserSpace.accessible(data, 1),
              UserSpace.change(data, page, 3), UserSpace.read(data, 1, { $0[0] }) == 0,
              UserSpace.read(extra, 1, { $0[0] }) == 0x22, !UserSpace.change(code, page, 3),
              UserSpace.read(code, 1, { $0[0] }) == 0x41
        else { Console.failure("VM child") }

        // A read-only page can still be shared when mprotect restores
        // write access. Simulate the retry path for a user-mode fault.
        guard UserSpace.change(extra, page, 1), UserSpace.clone(into: 2),
              !UserSpace.write(extra, 1, { $0[0] = 0xff }),
              !UserSpace.splitWrite(extra), UserSpace.change(extra, page, 3),
              UserSpace.write(extra + 27, 0, { _ in }),
              UserSpace.splitWrite(extra + 27), !UserSpace.splitWrite(extra),
              UserSpace.read(extra, 1, { $0[0] }) == 0x22,
              UserSpace.write(extra, 1, { $0[0] = 0x44 }),
              UserSpace.availableFrames == initial - 7
        else { Console.failure("VM restored write") }
        UserSpace.activate(2)
        guard UserSpace.read(extra, 1, { $0[0] }) == 0x22,
              !UserSpace.accessible(extra, 1, writing: true),
              UserSpace.change(extra, page, 3),
              !UserSpace.splitWrite(extra), UserSpace.write(extra, 1, { $0[0] = 0x55 })
        else { Console.failure("VM grandchild") }
        UserSpace.activate(1)
        UserSpace.destroy(2)
        guard UserSpace.read(extra, 1, { $0[0] }) == 0x44,
              UserSpace.availableFrames == initial - 5
        else { Console.failure("VM child copyout") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.read(extra, 1, { $0[0] }) == 0x33,
              UserSpace.change(data, page, 3), UserSpace.read(data, 1, { $0[0] }) == 0x74,
              UserSpace.change(base, size, nil), UserSpace.availableFrames == initial,
              place(size) == base else { Console.failure("VM cleanup") }
        #if arch(x86_64)
        heap(base: base, page: page, initial: initial)
        #endif
        swap(base: base, initial: initial)
        wiring(base: base, page: page, initial: initial)
        exhaustion(base: base, page: page, initial: initial)
        #if FULL_BASE
        guard World.withFile("/bin/sh", { text($0, base: base, page: page, initial: initial) }) != nil
        else { Console.failure("VM missing shell") }
        Console.write("VM immutable text passed\n")
        #endif
        Console.write("VM checks passed\n")
    }
    #endif

    #if FULL_BASE
    private static func text(_ file: Span<UInt8>, base: UInt64, page: UInt64, initial: Int) {
        // One whole RX page, one private tail. The next file byte must
        // not leak into padding, even after a protection change and fork.
        guard file.count > page * 2 else { Console.failure("VM short shell") }
        let tail = base + page
        let prefix = file.extracting(0..<(Int(page) + 1))
        guard UserSpace.reserveGuard(base, 2 * page),
              UserSpace.installMapping(base, 2 * page, 5, prefix, replacing: true),
              UserSpace.availableFrames == initial - 1,
              UserSpace.change(base, page, 0), UserSpace.clone(into: 1),
              UserSpace.availableFrames == initial - 1 else { Console.failure("VM text charge") }
        UserSpace.activate(1)
        guard !UserSpace.accessible(base, 1), !UserSpace.change(base, page, 3),
              UserSpace.change(base, page, 5), !UserSpace.inheritZero(base, page),
              !UserSpace.splitWrite(base), !UserSpace.write(base, 1, { _ in }),
              UserSpace.read(base, 1, { $0[0] }) == 0x7f,
              UserSpace.read(tail, 1, { $0[0] }) == file[Int(page)],
              UserSpace.read(tail + 1, page - 1, { bytes in
                  for i in 0..<bytes.count where bytes[i] != 0 { return false }
                  return true
              }) == true else { Console.failure("VM inherited text") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.change(base, 2 * page, nil), UserSpace.availableFrames == initial,
              UserSpace.installMapping(base, page, 5, file.extracting(1..<file.count), replacing: false),
              UserSpace.read(base, 1, { $0[0] }) == file[1],
              UserSpace.installMapping(tail, page, 3, file, replacing: false),
              UserSpace.availableFrames == initial - 2,
              UserSpace.write(tail, 1, { $0[0] = 0 }), file[0] == 0x7f
        else { Console.failure("VM private image copies") }

        // Whole read-only data pages use the immutable release directly.
        // Granting write access must detach the page before either alias
        // becomes writable, leaving other processes and the release intact.
        guard UserSpace.change(base, 2 * page, nil),
              UserSpace.installMapping(base, 2 * page, 1, file, replacing: false),
              UserSpace.availableFrames == initial,
              !UserSpace.change(base, page, 5), !UserSpace.write(base, 1, { _ in }),
              UserSpace.inheritZero(tail, page), UserSpace.clone(into: 1),
              UserSpace.availableFrames == initial - 1 else { Console.failure("VM data charge") }
        UserSpace.activate(1)
        guard UserSpace.read(tail, page, { bytes in
                  for i in 0..<bytes.count where bytes[i] != 0 { return false }
                  return true
              }) == true, UserSpace.change(base, page, 0), UserSpace.change(base, page, 3),
              UserSpace.availableFrames == initial - 2,
              UserSpace.write(base, 1, { $0[0] = 42 }), file[0] == 0x7f
        else { Console.failure("VM private data promotion") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.availableFrames == initial, UserSpace.read(base, 1, { $0[0] }) == 0x7f,
              UserSpace.read(tail, 1, { $0[0] }) == file[Int(page)]
        else { Console.failure("VM parent data") }

        // Count private ELF pages independently, including the partial
        // pages at both edges of each read-only or executable segment.
        guard let image = ELFImage.parse(file, machine: Platform.machine),
              var usage = UserSpace.loadWithUsage(image, file) else { Console.failure("VM ELF load") }
        var charged = (2 << 20) / Int(page) + 1 // stack and trampoline
        var writable: UInt64?
        var code: UInt64?
        for i in 0..<image.phnum {
            guard let s = image.segment(at: i, in: file), s.memorySize > 0 else { continue }
            var va = s.address & ~(page - 1)
            if s.flags == 6 { writable = image.base + va }
            if s.flags == 5 { code = image.base + va }
            while va < s.address + s.memorySize {
                if s.flags == 6 || va < s.address || va + page > s.address + s.fileSize { charged += 1 }
                va += page
            }
        }
        guard UserSpace.availableFrames == initial - charged else { Console.failure("VM ELF text charge") }
        let top: UInt64 = 0x0800_0000
        let larger: UInt64 = 4 << 20
        let last = top - larger
        guard !UserSpace.accessible(last, 1),
              UserSpace.resizeStack(from: 2 << 20, to: larger, usage: &usage),
              UserSpace.write(last, 1, { $0[0] = 31 }),
              UserSpace.resizeStack(from: larger, to: page, usage: &usage),
              !UserSpace.accessible(last, 1), !UserSpace.accessible(top - page - 1, 1),
              UserSpace.accessible(top - page, 1, writing: true),
              UserSpace.resizeStack(from: page, to: larger, usage: &usage),
              UserSpace.read(last, 1, { $0[0] }) == 31
        else { Console.failure("VM stack limit") }
        // rtld may repeat RW on writable ELF pages before it seals RELRO.
        // It must never regain write permission on a sealed page or on text.
        guard let writable, let code, writable < base, code < base,
              UserSpace.change(writable, page, 3),
              UserSpace.accessible(writable, page, writing: true),
              !UserSpace.change(code, page, 3), UserSpace.executable(code),
              UserSpace.change(writable, page, 1),
              !UserSpace.change(writable, page, 3),
              !UserSpace.accessible(writable, page, writing: true)
        else { Console.failure("VM ELF write protections") }
        UserSpace.destroy(0)
        guard UserSpace.availableFrames == initial else { Console.failure("VM ELF cleanup") }
    }
    #endif

    // 16 owners of a 16 MiB region commit the entire 256 MiB budget.
    // Leave one process slot empty to exercise a failed fork.
    private static func wiring(base: UInt64, page: UInt64, initial: Int) {
        let size = 16 * page // lazy zero-backed mapping
        guard UserSpace.populate(base, size, 3),
              UserSpace.reserveGuard(base + size, page),
              case .error(22) = UserSpace.lock(.max, 1, limit: size),
              case .error(22) = UserSpace.lock(.max - 1, 1, limit: size),
              case .error(12) = UserSpace.lock(base, size + page, limit: size + page),
              UserSpace.lockedBytes == 0,
              case .value(0) = UserSpace.lock(base, 1, limit: page),
              !UserSpace.splitWrite(base), UserSpace.lockedBytes == page,
              case .error(12) = UserSpace.lock(base, page, limit: page),
              case .value(0) = UserSpace.lock(base, page, limit: 2 * page),
              UserSpace.lockedBytes == page,
              UserSpace.write(base, 1, { $0[0] = 0x55 }),
              case .value(0) = UserSpace.advise(base, page, behavior: 5),
              UserSpace.read(base, 1, { $0[0] }) == 0x55,
              UserSpace.clone(into: 1), !UserSpace.splitWrite(base),
              UserSpace.lockedBytes == page, TopMemory.wired == 1 else { Console.failure("VM mlock") }
        let systemLimit = UserSpace.maxUserWired
        UserSpace.maxUserWired = 1
        guard case .value(0) = UserSpace.lock(base, page, limit: size),
              case .error(12) = UserSpace.lock(base + page, page, limit: size),
              !UserSpace.canWireAll() else { Console.failure("VM wire ceiling") }
        UserSpace.activate(1)
        guard case .error(12) = UserSpace.lock(base, page, limit: size) else {
            Console.failure("VM wire ceiling across fork")
        }
        UserSpace.maxUserWired = systemLimit
        guard UserSpace.lockedBytes == 0,
              UserSpace.write(base, 1, { $0[0] = 0x77 })
        else { Console.failure("VM unwired child") }
        UserSpace.activate(0)
        guard UserSpace.read(base, 1, { $0[0] }) == 0x55,
              UserSpace.change(base, page, 0), UserSpace.lockedBytes == page, TopMemory.wired == 1,
              !UserSpace.accessible(base, 1), UserSpace.change(base, page, 3),
              UserSpace.lockedBytes == page, TopMemory.wired == 1, !UserSpace.splitWrite(base),
              UserSpace.change(base + page, page, 0),
              case .error(12) = UserSpace.lock(base + page, page, limit: size)
        else { Console.failure("VM wired mprotect") }
        UserSpace.lockAll(unlocking: false)
        guard UserSpace.lockedBytes == size - page, !UserSpace.splitWrite(base + 2 * page),
              UserSpace.change(base, page, nil), UserSpace.lockedBytes == size - 2 * page
        else { Console.failure("VM mlockall") }
        UserSpace.lockAll(unlocking: true)
        UserSpace.destroy(1)
        guard UserSpace.lockedBytes == 0, TopMemory.wired == 0, UserSpace.change(base, size + page, nil),
              UserSpace.availableFrames == initial else { Console.failure("VM munlockall") }
    }

    #if arch(x86_64)
    private static func heap(base: UInt64, page: UInt64, initial: Int) {
        let start = base - page, end = base + 2 * page
        var usage = MemoryUsage(dataBase: start)
        func resize(_ address: UInt64) -> ResultCode {
            UserSpace.resizeBreak(address, usage: &usage, resources: ProcessResources(), wireFuture: true)
        }
        // A collision at the last page must leave the entire prefix empty.
        guard UserSpace.reserveGuard(base + page, page),
              case .error(12) = resize(end), !UserSpace.accessible(start, 1),
              !UserSpace.occupied(base), UserSpace.occupied(base + page),
              usage.data == 0, UserSpace.availableFrames == initial,
              UserSpace.change(base + page, page, nil),
              case .error(12) = resize(start + ProcessResources().dataLimit + 1),
              case .value(let actual) = resize(end - 1), actual == end,
              usage.data == 3 * page, UserSpace.lockedBytes == 3 * page,
              !UserSpace.executable(start), UserSpace.write(start, 1, { $0[0] = 0x55 })
        else { Console.failure("VM heap growth") }

        // An unrelated mmap in a hole cannot be discarded by shrinking.
        guard UserSpace.change(base + page, page, nil, removed: { usage.unmapped(resident: $0) }),
              UserSpace.populate(base + page, page, 3),
              UserSpace.write(base + page, 1, { $0[0] = 0x77 }),
              case .error(12) = resize(start), usage.data == 3 * page,
              UserSpace.read(start, 1, { $0[0] }) == 0x55,
              UserSpace.read(base + page, 1, { $0[0] }) == 0x77,
              UserSpace.change(base + page, page, nil),
              case .value(let final) = resize(start), final == start,
              usage.data == 0, usage.virtual == 0, usage.resident == 0,
              UserSpace.availableFrames == initial, UserSpace.lockedBytes == 0
        else { Console.failure("VM heap shrink") }
    }
    #endif

    #if XFCE
    // Inherit one file-backed and one anonymous executable page. Only
    // the anonymous page may regain write access. Drop the parent first.
    private static func text(base: UInt64, initial: Int) {
        let page: UInt64 = 4096
        let code: InlineArray<2, UInt8> = [0x41, 0x09]
        guard UserSpace.installMapping(base, page, 5, code.span, replacing: false),
              UserSpace.populate(base + page, page, 3),
              UserSpace.change(base + page, page, 5),
              UserSpace.clone(into: 1), UserSpace.availableFrames == initial - 3,
              !UserSpace.change(base, page, 3), UserSpace.change(base, 2 * page, nil),
              UserSpace.availableFrames == initial - 2
        else { Console.failure("VM text debit") }
        UserSpace.activate(1)
        guard UserSpace.read(base, 1, { $0[0] }) == 0x41,
              !UserSpace.change(base, page, 3), UserSpace.change(base + page, page, 3),
              UserSpace.write(base + page, 1, { $0[0] = 0x55 })
        else { Console.failure("VM text permissions") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.availableFrames == initial else { Console.failure("VM text release") }
    }
    #endif

    private static func swap(base: UInt64, initial: Int) {
        let page: UInt64 = 4096
        let size = 3 * page
        let reads = TopMemory.swapPagesIn, writes = TopMemory.swapPagesOut
        guard case .value = UserSpace.swap(enabling: true),
              UserSpace.populate(base, size, 3),
              UserSpace.write(base, size, { $0.update(repeating: 0xa5) }),
              case .value = UserSpace.advise(base, size, behavior: 4),
              SwapDevice.used == 3, UserSpace.availableFrames == initial,
              TopMemory.free == initial, TopMemory.swapPagesOut == writes + 3,
              UserSpace.inheritZero(base, page),
              UserSpace.change(base + page, page, 1),
              UserSpace.clone(into: 1), UserSpace.availableFrames == initial - 3
        else { Console.failure("VM swap debit") }
        UserSpace.activate(1)
        guard UserSpace.read(base, 1, { $0[0] }) == 0,
              UserSpace.read(base + page, 1, { $0[0] }) == 0xa5,
              !UserSpace.write(base + page, 1, { $0[0] = 1 }),
              UserSpace.write(base + 2 * page, 1, { $0[0] = 1 })
        else { Console.failure("VM swap fork") }
        UserSpace.activate(0)
        UserSpace.destroy(1)
        guard UserSpace.read(base + 2 * page, 1, { $0[0] }) == 0xa5,
              case .value = UserSpace.advise(base, page, behavior: 3),
              SwapDevice.used == 2, UserSpace.availableFrames == initial - 1,
              TopMemory.active == 1, TopMemory.swapPagesIn == reads + 1,
              UserSpace.change(base + page, page, 3),
              UserSpace.write(base + page, 1, { $0[0] = 0x5a }),
              UserSpace.change(base + page, page, 5), UserSpace.executable(base + page),
              !UserSpace.write(base + page, 1, { $0[0] = 0 }),
              UserSpace.read(base + page, 1, { $0[0] }) == 0x5a,
              SwapDevice.used == 1, UserSpace.availableFrames == initial - 2,
              case .value = UserSpace.advise(base + 2 * page, page, behavior: 5),
              SwapDevice.used == 0, UserSpace.availableFrames == initial - 3,
              UserSpace.read(base + 2 * page, 1, { $0[0] }) == 0,
              UserSpace.change(base, size, nil), UserSpace.availableFrames == initial,
              case .value = UserSpace.swap(enabling: false),
              TopMemory.swapPagesIn == reads + 2, TopMemory.swapPagesOut == writes + 3
        else { Console.failure("VM swap promotion") }
    }

    private static func exhaustion(base: UInt64, page: UInt64, initial: Int) {
        let owners = Int(UserSpace.pidMax) - 1
        let pages = initial / owners
        let size = UInt64(pages) * page
        let edge = base + page - 1
        guard UserSpace.populate(base, size, 3),
              UserSpace.write(edge, 2, { $0[0] = 0x41; $0[1] = 0x42 }),
              UserSpace.change(base + page, page, 0)
        else { Console.failure("VM reservation setup") }
        for index in 1..<owners {
            guard UserSpace.clone(into: index), UserSpace.availableFrames == initial - (index + 1) * pages
            else { Console.failure("VM reservation") }
        }
        guard UserSpace.availableFrames == 0, !UserSpace.clone(into: owners),
              !UserSpace.populate(base + size, page, 3), !UserSpace.occupied(base + size),
              UserSpace.populate(base + size, page, 0), !UserSpace.change(base + size, page, 3),
              !UserSpace.accessible(base + size, 1), UserSpace.change(base + size, page, nil)
        else { Console.failure("VM exhausted budget") }
        #if arch(x86_64)
        var usage = MemoryUsage(dataBase: base + size)
        guard case .error(12) = UserSpace.resizeBreak(base + size + page, usage: &usage,
                                                       resources: ProcessResources(), wireFuture: false),
              usage.data == 0, !UserSpace.occupied(base + size)
        else { Console.failure("VM exhausted heap") }
        #endif
        UserSpace.activate(owners)
        guard !UserSpace.occupied(base), !UserSpace.occupied(base + size - page)
        else { Console.failure("VM partial child") }

        // Even with no uncommitted frames, an untouched zero page can
        // become private. Neither mprotect nor a sibling may expose a write.
        UserSpace.activate(1)
        let last = base + size - page
        guard UserSpace.read(last, 1, { $0[0] }) == 0,
              UserSpace.change(last, page, 1), !UserSpace.splitWrite(last),
              UserSpace.change(last, page, 3), UserSpace.splitWrite(last),
              UserSpace.write(last, 1, { $0[0] = 42 }), UserSpace.availableFrames == 0
        else { Console.failure("VM deferred zero") }

        // A bad final page must not trigger a split on the valid prefix.
        guard !UserSpace.write(edge, 2, { _ in Console.failure("VM invalid copyout") }),
              UserSpace.splitWrite(edge), UserSpace.read(edge, 1, { $0[0] }) == 0x41,
              UserSpace.change(base + page, page, 3),
              UserSpace.write(edge, 2, { $0[0] = 1; $0[1] = 2 }),
              UserSpace.availableFrames == 0 else { Console.failure("VM split at capacity") }

        // A single successful copyout must privatize both pages.
        UserSpace.activate(2)
        guard UserSpace.read(last, 1, { $0[0] }) == 0,
              UserSpace.change(base + page, page, 3),
              UserSpace.write(edge, 2, { $0[0] = 3; $0[1] = 4 }),
              UserSpace.read(edge, 2, { $0[0] == 3 && $0[1] == 4 }) == true
        else { Console.failure("VM crossing copyout") }
        UserSpace.activate(1)
        guard UserSpace.read(edge, 2, { $0[0] == 1 && $0[1] == 2 }) == true
        else { Console.failure("VM sibling isolation") }
        UserSpace.activate(0)
        guard !UserSpace.accessible(base + page, 1), UserSpace.change(base + page, page, 3),
              UserSpace.read(edge, 2, { $0[0] == 0x41 && $0[1] == 0x42 }) == true,
              UserSpace.availableFrames == 0 else { Console.failure("VM parent isolation") }
        // The next allocation would fail without swap. Reclaim one
        // private page. Forced swapoff may not discard that page, even
        // with no ordinary frames left. Retry after releasing one frame.
        guard case .value = UserSpace.swap(enabling: true),
              UserSpace.populate(base + size, page, 3),
              UserSpace.availableFrames == 0, SwapDevice.used == 1,
              case .error(12) = UserSpace.swap(enabling: false, force: true),
              SwapDevice.used == 1, SwapDevice.active,
              UserSpace.change(base + size, page, nil),
              case .value = UserSpace.swap(enabling: false, force: true),
              SwapDevice.used == 0, !SwapDevice.active, UserSpace.availableFrames == 0,
              UserSpace.read(edge, 2, { $0[0] == 0x41 && $0[1] == 0x42 }) == true
        else { Console.failure("VM swap at capacity") }
        for index in 1..<owners { UserSpace.destroy(index) }
        guard UserSpace.availableFrames == initial - pages, UserSpace.change(base, size, nil),
              UserSpace.availableFrames == initial else { Console.failure("VM reservation cleanup") }
    }
}
#endif
