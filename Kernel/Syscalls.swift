// FreeBSD 15.2, arm64. See sys/sys/syscall.h and sys/arm64/arm64/vm_machdep.c.
// Use typed results so a failed call can never silently report success.
enum ResultCode {
    case value(UInt64)
    case error(UInt64)

    func apply(to frame: inout UserFrame) {
        #if arch(x86_64)
        switch self {
        case .value(let n):
            frame.x8 = n  // rax
            frame.x2 = 0  // rdx
            frame.pstate &= ~1
        case .error(let errno):
            frame.x8 = errno
            frame.pstate |= 1
        }
        #else
        let carry: UInt64 = 1 << 29
        switch self {
        case .value(let n):
            frame.x0 = n
            frame.x1 = 0
            frame.pstate &= ~carry
        case .error(let errno):
            frame.x0 = errno
            frame.pstate |= carry
        }
        #endif
    }
}

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var n: UInt64 = 0
        for i in 0..<8 { n |= UInt64(self[offset + i]) << (8 * i) }
        return n
    }
}

struct Process {
    var jid: UInt64 = 0
    var ppid: UInt64
    var info = ProcessInfo()
    var fs = Filesystem()
    var memory = MemoryUsage()
    var wireFuture = false

    private func collect(_ vector: UInt64, environment: Bool,
                         into args: inout ExecArguments) -> UInt64? {
        if environment && vector == 0 { return nil }
        var slot = vector
        while true {
            guard let pointer = UserSpace.read(slot, 8, { $0.littleWord(at: 0) }) else { return 14 }
            if pointer == 0 { return !environment && slot == vector ? 22 : nil }
            guard let fits = UserSpace.string(pointer, limit: UInt64(args.capacity), tooLong: false, {
                args.append($0, environment: environment)
            })
            else { return 14 }
            if !fits { return 7 } // E2BIG
            slot += 8  // bounded by UserSpace.read
        }
    }

    private struct Interpreters {
        let shell, linker: Filesystem.Interpreter
        let freshSlot: Int?
        let stackLimit: UInt64

        func loadImage(_ bytes: Span<UInt8>, _ args: borrowing ExecArguments, directLinker: Bool,
                       footprint: inout MemoryUsage, errno: inout UInt64) -> UserFrame? {
            let script = args.shellScript
            func load(_ image: Span<UInt8>) -> Executable? {
                // All user strings have been staged. From here on only
                // kernel-owned bytes are used to construct the new image.
                if let freshSlot { UserSpace.activate(freshSlot) }
                return Executable.loadELF(image, directLinker: !script && directLinker,
                                          stackLimit: stackLimit) { body in
                    switch linker.contents(body) {
                    case .value(let loaded): return loaded
                    case .error(let error): errno = error; return nil
                    }
                }
            }
            let result = script ? shell.contents(load) : .value(load(bytes))
            switch result {
            case .error(let error): errno = error; return nil
            case .value(let image):
                guard let executable = image, let sp = UserSpace.prepare(executable, args) else { return nil }
                footprint = executable.memory
                return Process.entry(pc: executable.start, stack: sp)
            }
        }
    }

    // The parent of an RFSPAWN child retains the page tables. Copy back
    // only the bookkeeping for the shared address space, never credentials,
    // file descriptors or signal dispositions.
    mutating func updateMap(from child: borrowing Process) {
        memory = child.memory
        anon = child.anon
        guardAllocated = child.guardAllocated
        wireFuture = child.wireFuture
    }

    mutating func exec(_ r: inout UserFrame, freshSlot: Int? = nil) -> ResultCode? {
        if r.x8 == 415 && r.x0 != 0 && r.x1 != 0 {
            // exec_copyin_args validates the path before the MAC hook.
            guard let fits = UserSpace.string(r.x0, limit: 1024, tooLong: false, { _ in true })
            else { return .error(14) }
            if !fits { return .error(7) }
        }
        var args = ExecArguments()
        if let e = collect(r.x1, environment: false, into: &args) { return .error(e) }
        if let e = collect(r.x2, environment: true, into: &args) { return .error(e) }
        // mac_execve_enter skips a NULL label, otherwise requires a
        // credential labeling policy before any label pointer is read.
        if r.x8 == 415 && r.x3 != 0 { return .error(22) }
        // Resolve the image and stage argv/envp before replacing the
        // address space. All entry points share the exec commit below.
        var updated = info
        var image: Filesystem.ExecutableFile?
        var footprint = MemoryUsage()
        var errno: UInt64 = 8
        let interpreters = Interpreters(shell: .init("/bin/sh".utf8Span.span, in: fs, uid: uid),
                                         linker: .init("/libexec/ld-elf.so.1".utf8Span.span, in: fs, uid: uid),
                                         freshSlot: freshSlot, stackLimit: resources.stackLimit)
        let loaded: Filesystem.ExecutableResult<UserFrame?>
        if r.x8 == 492 {
            loaded = fs.descriptorExecutable(r.x0, uid: uid, identified: { image = $0 }) { path, bytes in
                // FreeBSD's script activator needs /dev/fd/N. Until that
                // namespace exists, accept only native ELF descriptors.
                if bytes.count >= 2 && bytes[0] == 35 && bytes[1] == 33 { return nil }
                if let error = args.stageExecPath(path) { errno = error; return nil }
                if path.isEmpty { updated.rename("rescue".utf8Span.span) }
                else { updated.rename(path) }
                return interpreters.loadImage(bytes, args, directLinker: path.equals("/libexec/ld-elf.so.1"),
                                              footprint: &footprint, errno: &errno)
            }
        } else {
            var directLinker = false
            guard UserSpace.string(r.x0, { path in
                updated.rename(path)
                directLinker = path.equals("/libexec/ld-elf.so.1")
                return true }) == true else { return .error(14) }
            loaded = fs.executableResult(r.x0, uid: uid, identified: { image = $0 }, resolved: { directory, leaf in
                updated.image = ProcessInfo.Image(directory, leaf: leaf)
            }) { bytes -> UserFrame? in
                guard let error = UserSpace.string(r.x0, { path in
                    args.stageScript(bytes, path: path) ?? args.stageExecPath(path)
                }) else { errno = 14; return nil }
                if let error { errno = error; return nil }
                if args.shellScript { updated.rename("/bin/sh".utf8Span.span) }
                return interpreters.loadImage(bytes, args, directLinker: directLinker,
                                              footprint: &footprint, errno: &errno)
            }
        }
        switch loaded {
        case .error(let code): return .error(code)
        case .value(nil): return .error(errno)
        case .value(let registers?): r = registers
        }
        footprint.peak = max(memory.peak, footprint.peak)
        memory = footprint
        // The loader stages argv and envp in four pages before user entry.
        // A smaller inherited limit may hide some of those pages.
        if resources.stackLimit < InitialStack.maximumBytes {
            precondition(UserSpace.resizeStack(from: memory.stack, to: resources.stackLimit, usage: &memory))
        }
        wireFuture = false
        info = updated
        anon = AnonymousMemory()
        guardAllocated = false
        fs.onExec(args.shellScript ? interpreters.shell.file : image)
        signals.onExec()
        credentials.onExec()
        return nil
    }

    var pid: UInt64
    var session: UInt64 = 0
    var group: UInt64 = 0
    // A process inherits its session login on fork and copies it into
    // a new session on setsid. The scheduler broadcasts setlogin changes.
    var loginName = InlineArray<33, UInt8>(repeating: 0)
    private(set) var credentials: Credentials
    var uid: UInt64 { credentials.uid }
    var resources = ProcessResources()
    var signals = SignalState()

    init(path: StaticString, asInit: Bool = false) {
        pid = asInit ? 1 : 2
        ppid = asInit ? 0 : 1
        credentials = Credentials(asInit ? 0 : 1000)
        fs.groups = credentials.groups
        if !asInit { session = 2; group = 2 }
        path.withUTF8Buffer { buffer in
            // The command is copied out of this borrowed literal.
            unsafe info.rename(buffer.span)
            unsafe fs.bootText(buffer.span, uid: uid)
        }
    }
    var anon = AnonymousMemory()
    private var guardAllocated = false

    private func output(_ address: UInt64, _ count: UInt64) -> ResultCode {
        if count == 0 { return .value(0) }
        return UserSpace.read(address, count) { bytes in
            for i in 0..<bytes.count { fs.writeConsole(bytes[i]) }
            return ResultCode.value(count)
        } ?? .error(14)
    }

    private func writev(_ address: UInt64, _ count: UInt64) -> ResultCode {
        guard count <= 1024 else { return .error(22) }
        if count == 0 { return .value(0) }
        return UserSpace.read(address, count * 16) { vectors -> ResultCode in
            var total: UInt64 = 0
            for i in 0..<Int(count) {
                let base = vectors.littleWord(at: i * 16)
                let length = vectors.littleWord(at: i * 16 + 8)
                switch output(base, length) {
                case .value(let n): total += n
                case .error(let e): return total == 0 ? .error(e) : .value(total)
                }
            }
            return .value(total)
        } ?? .error(14)
    }

    #if hasFeature(Embedded)
    // Keep complex placements, file mappings and resource changes in
    // installMap. A failed probe must not advance the placement cursor.
    mutating func privateMapping(_ vm: Int, _ r: UserFrame) -> UInt64? {
        guard r.x1 > 0 && r.x1 <= 4 << 20 else { return nil }
        let prot: UInt64 = r.x2 == 2 ? 3 : r.x2
        if r.x8 == 477 {
            let flags = r.x3 & 0xffff_ffff
            guard !wireFuture, flags == 0x1002 || flags == 0x1000,
                  prot == 1 || prot == 3, r.x4 & 0xffff_ffff == 0xffff_ffff,
                  r.x5 == 0, ExtendedError.mappingError(r) == nil else { return nil }
            #if XFCE && PACKAGES
            if r.x0 >= AnonymousMemory.extendedStart || (r.x0 == 0 && r.x1 >= 1 << 20) { return nil }
            #endif
            var cursor = anon
            guard let va = cursor.allocate(hint: r.x0, length: r.x1, protection: prot,
                                           flags: flags, descriptor: .max, offset: 0),
                  UserSpace.privateMap(vm, va, r.x1, prot) else { return nil }
            anon = cursor
            memory.mapped(r.x1)
            return va
        }
        guard r.x8 == 73 || prot == 0 || prot == 1 || prot == 3,
              UserSpace.privateChange(vm, r.x0, r.x1, r.x8 == 73 ? nil : prot) else { return nil }
        if r.x8 == 73 {
            for _ in 0..<((r.x1 + 4095) / 4096) { memory.unmapped(resident: true) }
        }
        return 0
    }
    #endif

    private mutating func mmap(_ r: UserFrame) -> ResultCode {
        if let error = ExtendedError.mappingError(r) { return .error(error) }
        if wireFuture && !UserSpace.canWire(r.x1, limit: resources.lockLimit) { return .error(12) }
        #if XFCE && PACKAGES
        // Private anonymous code caches start RW. Alternate RW and RX
        // on faults. No PTE ever grants both permissions at once.
        let flags = r.x3 & 0xffff_ffff
        // mappingError already validated PROT_MAX. PCRE2 supplies an
        // explicit RWX ceiling in addition to the three requested bits.
        let code = r.x2 & 7 == 7 && (flags == 0x1002 || flags == 0x1012)
            && r.x4 & 0xffff_ffff == 0xffff_ffff && r.x5 == 0
        var request = r
        if code { request.x2 = 3 }
        let result = installMap(request)
        if code, case .value(let address) = result { UserSpace.markCodeCache(address, r.x1) }
        #else
        let result = installMap(r)
        #endif
        if wireFuture, case .value(let address) = result { UserSpace.wireMapped(address, r.x1) }
        return result
    }

    private mutating func installMap(_ r: UserFrame) -> ResultCode {
        // The FreeBSD ABI passes flags and the file descriptor as int.
        let flags = r.x3 & 0xffff_ffff
        // Both supported MMUs grant read access to writable pages.
        // Check PROT_MAX first, then select the hardware protection.
        let requested = r.x2 & 0xffff_ffff
        let prot: UInt64 = requested == 2 ? 3 : requested
        let fd = r.x4 & 0xffff_ffff
        if fd != 0xffff_ffff && fs.pathOnly(Int(fd)) { return .error(19) } // ENODEV
        if !guardAllocated, r.x0 == 0x07df_f000, r.x1 == 4096, prot == 0,
           flags == 0x1000, fd == 0xffff_ffff, r.x5 == 0 {
            guardAllocated = true
            return .value(r.x0)
        }
        // libthr requests anonymous read/write stacks and protects
        // their low guard page separately with mprotect.
        let mode = flags & ~0x60000  // NOCORE, PREFAULT_READ
        let options: UInt64
        switch mode & 0x00ff_ffff {
        case 0x400, 0x402, 0x1400, 0x1402:
            guard prot == 3, fd == 0xffff_ffff else { return .error(22) }
            options = 0x1002 | (mode & 0xff00_0000)
        default: options = mode
        }
        var memory = anon
        #if PACKAGES
        // Borrow complete pages of temporary files until the first private
        // write. Fixed overlays, executable images, partial tails and disk
        // cache entries retain the loader's independent snapshot path.
        if options == 2, prot == 1 || prot == 3, r.x1 & 4095 == 0, r.x5 & 4095 == 0,
           let file = fs.privateFileSlot(fd),
           r.x5 <= file.size, r.x1 <= file.size - r.x5 {
            guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: prot,
                                           flags: 0x1002, descriptor: .max, offset: 0)
            else { return .error(memory.error) }
            guard UserSpace.mapPrivateFile(file.index, address: va, offset: r.x5, length: r.x1,
                                           size: file.size, protection: prot) else { return .error(12) }
            self.memory.mapped(r.x1)
            anon = memory
            return .value(va)
        }
        if options == 1 || options == 0x801, let file = fs.packageFile(fd) {
            // MAP_NOSYNC is a natural fit for volatile slots. Disk-backed
            // files still require the normal snapshot writeback policy.
            if options & 0x800 != 0 && !file.volatile { return .error(22) }
            guard file.readable && (prot <= 1 || (prot == 3 && file.writable)) else { return .error(13) }
            guard r.x5 <= file.size, r.x1 <= file.size - r.x5 else { return .error(22) }
            guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: prot,
                                           flags: 0x1002, descriptor: .max, offset: 0)
            else { return .error(memory.error) }
            guard UserSpace.mapFile(file.index, address: va, offset: r.x5, length: r.x1, size: file.size,
                                    protection: prot, writable: file.writable, volatile: file.volatile) else { return .error(22) }
            self.memory.mapped(r.x1)
            anon = memory
            return .value(va)
        }
        #endif
        let type = options & 0x00ff_ffff
        let sharedAnonymous = type == 0x1001
        if sharedAnonymous && (fd != 0xffff_ffff || r.x5 != 0) { return .error(22) }
        let object = fs.sharedMemory(fd)
        if sharedAnonymous || object != nil {
            guard sharedAnonymous || type == 1 || type == 2 else { return .error(22) }
            guard prot == 0 || prot == 1 || prot == 3 else { return .error(13) }
            guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: prot,
                                           flags: 0x1002 | (options & 0xff00_0000), descriptor: .max, offset: 0)
            else { return .error(memory.error) }
            let result = PosixSHM.access {
                if let object {
                    return $0.map(object.index, writable: object.writable, at: va, offset: r.x5,
                                  size: r.x1, prot: prot, shared: type == 1)
                }
                return $0.anonymous(at: va, size: r.x1, prot: prot)
            }
            if case .value = result {
                self.memory.mapped(r.x1)
                anon = memory
            }
            return result
        }
        #if GRAPHICS && FRAMEBUFFER
        if let access = fs.framebufferMode(fd, uid: uid) {
            guard case .value(let mode) = access else { return access }
            guard options == 1 else { return .error(22) } // MAP_SHARED only
            guard prot & 4 == 0, prot & 2 == 0 || mode & 2 != 0 else { return .error(13) }
            guard let mapping = Framebuffer.Mapping(offset: r.x5, count: r.x1,
                                                     protection: prot, writable: mode & 2 != 0, drm: mode == 6) else { return .error(22) }
            guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: 0,
                                           flags: 0x1002, descriptor: .max, offset: 0)
            else { return .error(memory.error) }
            guard UserSpace.installFramebuffer(va, mapping) else { return .error(22) }
            self.memory.mapped(mapping.count)
            anon = memory
            return .value(va)
        }
        #endif
        #if PACKAGES && XFCE
        if prot == 0, r.x1 >= 512 << 20, fd == 0xffff_ffff, r.x5 == 0,
           options & 0x00ff_ffff == 0x1002 || options & 0x00ff_ffff == 0x1000 {
            let shift = options >> 24
            guard shift <= 1 || (12...63).contains(shift) else { return .error(22) }
            guard !wireFuture, let start = anon.reserveSparse(r.x1, flags: options) else { return .error(12) }
            self.memory.mapped(r.x1, reservation: true)
            return .value(start)
        }
        if options == 0x1012 && r.x0 >= AnonymousMemory.sparseStart && r.x0 < AnonymousMemory.sparseEnd {
            guard fd == 0xffff_ffff, r.x5 == 0, !wireFuture,
                  let range = anon.sparseRange(r.x0, r.x1) else { return .error(22) }
            if prot == 0 {
                self.memory.resident -= UserSpace.resetSparse(range)
                return .value(r.x0)
            }
            guard prot == 1 || prot == 3 || prot == 5 else { return .error(22) }
            guard UserSpace.prepareSparse(range) else { return .error(12) }
        }
        #endif
        if options == 0x1012 { // fixed anonymous overlay of a reservation
            var error: UInt64 = 22
            guard fd == 0xffff_ffff, r.x5 == 0,
                  UserSpace.installMapping(r.x0, r.x1, prot, nil, replacing: true,
                                           removed: { self.memory.resident -= $0 },
                                           outOfMemory: { error = 12 })
            else { return .error(error) }
            self.memory.mapped(r.x1, reservation: prot == 0, replacing: true)
            return .value(r.x0)
        }
        #if NATIVE_DISK && hasFeature(Embedded)
        if options == 1 || options == 0x801, let file = fs.nativeMapping(fd) {
            guard file.readable && (prot <= 1 || (prot == 3 && file.writable)) else { return .error(13) }
            guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: prot,
                                           flags: 0x1002, descriptor: .max, offset: 0)
            else { return .error(memory.error) }
            let result = PosixSHM.access {
                $0.mapNative(file.index, writable: file.writable, at: va, offset: r.x5, size: r.x1, prot: prot)
            }
            if case .value = result {
                self.memory.mapped(r.x1)
                anon = memory
            }
            return result
        }
        #endif
        let sharedImage = options == 1 && fs.immutableFile(fd)
        if sharedImage || options == 2 || options == 0x12 {
            if sharedImage && prot & 2 != 0 { return .error(13) }
            if prot & 4 != 0 && !fs.permitsExecution(fd) { return .error(13) }
            let fixed = options == 0x12
            // Use the requested permission, before the MMU adds implicit read access.
            let writeOnly = !sharedImage && requested == 2
            let result = fs.withContents(fd, privateWriteOnly: writeOnly, readDenied: ResultCode.error(13)) { bytes -> ResultCode in
                guard r.x5 < UInt64(bytes.count), r.x5 & 4095 == 0 else { return .error(22) }
                let address: UInt64
                if fixed {
                    address = r.x0
                } else {
                    guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: 0,
                                                   flags: 0x1002, descriptor: .max, offset: 0)
                    else { return .error(memory.error) }
                    address = va
                }
                let source = bytes.extracting(Int(r.x5)..<bytes.count)
                guard UserSpace.installMapping(address, r.x1, prot, source, replacing: fixed, shared: sharedImage)
                else { return .error(22) }
                return .value(address)
            } ?? .error(9)
            if case .value = result {
                anon = memory
                self.memory.mapped(r.x1, replacing: fixed)
            }
            return result
        }
        let guardOnly = options & 0x2000 != 0
        func place(_ memory: inout AnonymousMemory, _ extended: Bool) -> UInt64? {
            guard let va = memory.allocate(hint: r.x0, length: r.x1, protection: prot,
                                           flags: guardOnly ? flags : options, descriptor: fd,
                                           offset: r.x5, extended: extended, stack: mode & 0x400 != 0) else { return nil }
            #if XFCE && PACKAGES
            if extended {
                return UserSpace.installExtended(va, r.x1, prot, guardOnly: guardOnly) ? va : nil
            }
            #endif
            let ok = guardOnly ? UserSpace.reserveGuard(va, r.x1) : UserSpace.populate(va, r.x1, prot)
            return ok ? va : nil
        }
        #if XFCE && PACKAGES
        // Large private heaps and libthr stacks should not crowd out rtld
        // and shared file mappings. Honor explicit placement and alignment.
        let fixed = options & 0x10 != 0
        let high = r.x0 >= AnonymousMemory.extendedStart && r.x0 < AnonymousMemory.extendedEnd
        let preferHigh = high || (!fixed && ((mode & 0x400) != 0 || (options >> 24) > 26 ||
            (r.x0 == 0 && prot != 0 && r.x1 >= 1 << 20)))
        var start = place(&memory, preferHigh)
        if start == nil && !fixed && (options >> 24) <= 26 { start = place(&memory, !preferHigh) }
        #else
        let start = place(&memory, false)
        #endif
        guard let va = start else { return .error(memory.error == 0 ? 12 : memory.error) }
        self.memory.mapped(r.x1, reservation: prot == 0)
        anon = memory
        return .value(va)
    }

    mutating func dispatch(_ r: UserFrame) -> ResultCode {
        if let result = credentials.call(r) {
            fs.groups = credentials.groups
            return result
        }
        if let result = resources.call(r, pid: pid, uid: uid, resizeStack: { old, new in
            UserSpace.resizeStack(from: old, to: new, usage: &memory)
        }) {
            fs.descriptorLimit = resources.descriptorLimit
            fs.fileSize.bytes = resources.fileSizeLimit
            return result
        }
        if let result = signals.call(r) { return result }
        #if NETWORK && LOCAL_SOCKETS
        if let result = fs.localCall(r, uid: uid, pid: pid, realUID: credentials.realUID, realGID: credentials.realGID) { return result }
        #endif
        if r.x8 == 92 && (11...13).contains(r.x1) { return fs.recordLock(r, owner: pid) }
        if r.x8 == 148 {
            // FreeBSD checks allow.quotas before namei. No SwiftBSD jail
            // currently grants this privilege on its host's filesystem.
            guard jid == 0 else { return .error(1) }
            if UInt32(truncatingIfNeeded: r.x2) == .max {
                var request = r
                request.x2 = r.x1 & 255 == 1 ? credentials.realGID : credentials.realUID
                return fs.call(request, uid: uid) ?? .error(78)
            }
        }
        if let result = fs.call(r, uid: uid, mayYield: true) {
            if fs.fileSize.takeSignal() { signals.post(25) } // SIGXFSZ
            return result
        }
        if let result = Mounts.call(r, fs: fs, uid: uid) { return result }
        if let result = SystemInfo.call(r, uid: uid) { return result }
        switch r.x8 {
        case 4, 121:  // write, writev
            return r.x8 == 4 ? output(r.x1, r.x2) : writev(r.x1, r.x2)
        #if arch(x86_64)
        case 17:
            return UserSpace.resizeBreak(r.x0, usage: &memory, resources: resources, wireFuture: wireFuture)
        #endif
        case 85, 424, 582: // swapon, freebsd13_swapoff, swapoff
            guard uid == 0 && jid == 0 else { return .error(1) }
            let flags = r.x8 == 582 ? UInt32(truncatingIfNeeded: r.x1) : 0
            guard flags <= 1 else { return .error(22) }
            if case .error(let error) = fs.swapTarget(r.x0, enabling: r.x8 == 85) { return .error(error) }
            return UserSpace.swap(enabling: r.x8 == 85, force: flags == 1)
        case 300...309, 337, 444: return KernelModules.call(r, uid: uid)
        case 36: // sync
            #if NATIVE_DISK && hasFeature(Embedded)
            if !NativeFiles.writebackOK || !PosixSHM.syncNative() || !NativeFiles.checkpoint() { return .error(5) }
            #endif
            #if STORAGE
            if !Filesystem.sync() { return .error(5) }
            #endif
            #if NATIVE_DISK && ZFS_ROTATION_TESTS && hasFeature(Embedded)
            if uid == 0 && !NativeFiles.rotateTestLog() { return .error(5) }
            #endif
            return .value(0)
        case 55:
            guard uid == 0 else { return .error(1) }
            guard r.x0 & 0x4008 != 0 else { return .error(45) }
            #if NATIVE_DISK && hasFeature(Embedded)
            if r.x0 & 4 == 0 && (!NativeFiles.writebackOK || !PosixSHM.syncNative()) { return .error(5) }
            if !NativeFiles.checkpoint() { return .error(5) }
            #endif
            #if STORAGE
            if r.x0 & 4 == 0 && !Filesystem.sync() { return .error(5) } // RB_NOSYNC
            #endif
            Console.write("System halted\n")
            power_off()
        case 175: // setfib, net.fibs is one and all sockets use table zero
            return UInt32(truncatingIfNeeded: r.x0) == 0 ? .value(0) : .error(22)
        case 20: return .value(pid)
        case 81: return .value(group)
        case 39: return .value(ppid)
        case 147:
            if group == pid { return .error(1) }
            group = pid
            session = pid
            fs.newSession(pid)
            return .value(pid)
        case 50:
            guard uid == 0 else { return .error(1) }
            return UserSpace.string(r.x0, limit: UInt64(loginName.count), tooLong: ResultCode.error(22)) { name in
                loginName = .init(repeating: 0)
                for i in 0..<name.count { loginName[i] = name[i] }
                return .value(0)
            } ?? .error(14)
        case 49:
            var length = 1
            while length < loginName.count && loginName[length - 1] != 0 { length += 1 }
            guard UInt32(truncatingIfNeeded: r.x1) >= length else { return .error(34) }
            return UserSpace.write(r.x0, UInt64(length)) { data in
                for i in 0..<length { data[i] = loginName[i] }
            } ? .value(0) : .error(14)
        case 21, 22, 378: return fs.mountCall(r, uid: uid)
        case 54: return .error(25)     // ENOTTY
        case 65: return UserSpace.queryMapping(r.x0, r.x1, flags: r.x2, vector: nil)
        case 75: return UserSpace.advise(r.x0, r.x1, behavior: r.x2 & 0xffff_ffff)
        case 78: return UserSpace.queryMapping(r.x0, r.x1, flags: 0, vector: r.x2)
        case 73, 74:
            let protection: UInt64 = r.x2 == 2 ? 3 : r.x2
            #if PACKAGES && XFCE
            if r.x0 >= AnonymousMemory.sparseStart && r.x0 < AnonymousMemory.sparseEnd {
                guard let range = anon.sparseRange(r.x0, r.x1) else { return .error(22) }
                if r.x8 == 73 {
                    guard anon.releaseSparse(range) else { return .error(12) }
                    memory.resident -= UserSpace.resetSparse(range)
                    memory.virtual -= range.upperBound - range.lowerBound
                    return .value(0)
                }
                if r.x2 == 0 {
                    UserSpace.hideSparse(range)
                    return .value(0)
                }
                guard protection == 1 || protection == 3 || protection == 5 else { return .error(22) }
                guard UserSpace.prepareSparse(range, pageInSwap: protection == 5) else { return .error(12) }
            }
            #endif
            var error: UInt64 = 22
            var added: UInt64 = 0
            let ok = UserSpace.change(r.x0, r.x1, r.x8 == 73 ? nil : protection,
                                      failure: { error = $0 }, committed: { added = $0 }) { backed in
                memory.unmapped(resident: backed)
            }
            if added != 0 { memory.mapped(added, replacing: true) }
            return ok ? .value(0) : .error(error)
        case 203, 204:
            return UserSpace.lock(r.x0, r.x1, limit: resources.lockLimit, unlocking: r.x8 == 204)
        case 324: // mlockall(MCL_CURRENT | MCL_FUTURE)
            let flags = UInt32(truncatingIfNeeded: r.x0)
            guard flags > 0 && flags <= 3 else { return .error(22) }
            if flags & 1 != 0 {
                guard memory.virtual <= resources.lockLimit, UserSpace.canWireAll() else { return .error(12) }
                UserSpace.lockAll(unlocking: false)
            }
            if flags & 2 != 0 { wireFuture = true }
            return .value(0)
        case 325:
            wireFuture = false
            UserSpace.lockAll(unlocking: true)
            return .value(0)
        case 477: return mmap(r)
        case 250: // minherit(INHERIT_ZERO) for libc arc4random state
            guard r.x2 == 3, UserSpace.inheritZero(r.x0, r.x1) else { return .error(22) }
            return .value(0)
        case 563: // getrandom
            // GRND_RANDOM is ignored. Like FreeBSD, treat GRND_INSECURE
            // as NONBLOCK and never substitute unseeded bytes.
            let flags = UInt32(truncatingIfNeeded: r.x2)
            guard flags & ~7 == 0, r.x1 <= Int.max else { return .error(22) }
            if r.x1 == 0 { return .value(0) }
            var complete = true
            let ok = UserSpace.write(r.x0, r.x1) { complete = SystemInfo.random(&$0) }
            if !complete { return .error(flags & 5 == 0 ? 5 : 35) }
            return ok ? .value(r.x1) : .error(14)
        default: return .error(78)  // ENOSYS
        }
    }

    static func entry(pc: UInt64, stack: UInt64) -> UserFrame {
        var r = UserFrame()
        r.pc = pc
        #if arch(x86_64)
        r.sp = stack - 8
        r.pstate = 2
        #else
        r.sp = stack
        #endif
        r.x0 = stack
        return r
    }

    enum TrapResult {
        case syscall, preempt, retry, signal(UInt16, UInt32, UInt64)
        #if ABI_OBSERVE
        case indirect(UInt64)
        #endif
    }

    static func trap(_ r: inout UserFrame, esr: UInt64, isChild: Bool) -> TrapResult {
        if esr == .max { return .preempt }
        #if arch(x86_64)
        let syscall = esr == 0
        #else
        let syscall = esr >> 26 == 0x15 && esr & 0xffff == 0
        #endif
        guard syscall else {
            #if arch(x86_64)
            let writeFault = esr == 0x8000_0000_0000_070e // user write to present page
            #else
            // EL0 L3 permission fault on a store, not cache maintenance,
            // a stage-1 table walk or an abort with invalid FAR.
            let writeFault = (esr >> 26) & 0x3f == 0x24 && esr & 0x7ff == 0x4f
            #endif
            #if XFCE && PACKAGES
            #if arch(x86_64)
            let readFault = esr == 0x8000_0000_0000_050e
            #else
            // Cache maintenance needs read access even when ESR.WnR is set.
            // Firefox touches lazily backed pages with a cache operation,
            // reporting a level-3 permission fault with CM and WnR set.
            let syndrome = esr & 0x7ff
            let readFault = (esr >> 26) & 0x3f == 0x24 &&
                (syndrome == 0xf || syndrome & 0x7bf == 0x10f)
            #endif
            if readFault && UserSpace.faultZeroRead(r.far) { return .retry }
            #endif
            if writeFault && UserSpace.splitWrite(r.far) { return .retry }
            #if XFCE && PACKAGES
            #if arch(x86_64)
            let fetchFault = esr == 0x8000_0000_0000_150e
            #else
            let fetchFault = (esr >> 26) & 0x3f == 0x20 && esr & 0x7ff == 0xf
            #endif
            if (writeFault || fetchFault) && UserSpace.codeFault(r.far, writing: writeFault) {
                return .retry
            }
            #endif
            if isChild {
                #if arch(x86_64)
                switch esr & 255 {
                case 0: return .signal(8, 2, r.pc) // FPE_INTDIV
                case 16, 19: return .signal(8, 7, r.pc)
                case 6: return .signal(4, 1, r.pc) // ILL_ILLOPC
                case 1: return .signal(5, 2, r.pc) // TRAP_TRACE
                case 3: return .signal(5, 1, r.pc) // TRAP_BRKPT
                default: return .signal(11, UserSpace.faultCode(r.far), r.far)
                }
                #else
                switch esr >> 26 {
                case 0: return .signal(4, 1, r.pc)
                case 0x0d: return .signal(4, 2, r.pc) // BTI exception
                case 0x3c: return .signal(5, 1, r.pc)
                case 0x32: return .signal(5, 2, r.pc) // software step
                case 0x22: return .signal(10, 1, r.pc) // BUS_ADRALN
                case 0x26: return .signal(10, 1, r.sp)
                default: return .signal(11, UserSpace.faultCode(r.far), r.far)
                }
                #endif
            }
            Console.write("FAIL user fault ")
            Console.fault(esr, r.pc, r.far)
        }
        // libc and libthr also use syscall(2) and __syscall(2).
        #if ABI_OBSERVE
        let entry = r.x8
        #endif
        if r.x8 == 0 || r.x8 == 198 {
            r.x8 = r.x0
            r.x0 = r.x1
            r.x1 = r.x2
            r.x2 = r.x3
            r.x3 = r.x4
            r.x4 = r.x5
            #if arch(arm64)
            r.x5 = r.x6
            #if NETWORK
            if r.x8 >= 472 && r.x8 <= 474 { r.x6 = r.x7 }
            #endif
            #else
            r.x5 = UserSpace.read(r.sp &+ 8, 8) { $0.littleWord(at: 0) } ?? 0
            #if NETWORK
            // x6 stores callee-saved RBX. Keep the seventh argument in
            // the unused amd64 frame slot x15, including across IO retries.
            if r.x8 >= 472 && r.x8 <= 474 {
                r.x15 = UserSpace.read(r.sp &+ 16, 8) { $0.littleWord(at: 0) } ?? .max
            }
            #endif
            #endif
        } else {
            #if NETWORK && arch(x86_64)
            if r.x8 >= 472 && r.x8 <= 474 {
                r.x15 = UserSpace.read(r.sp &+ 8, 8) { $0.littleWord(at: 0) } ?? .max
            }
            #endif
        }
        #if TRACE
        Console.write("svc "); Console.hex(r.x8)
        Console.write(" "); Console.hex(r.x0)
        Console.write(" "); Console.hex(r.x1)
        Console.write(" "); Console.hex(r.x2)
        Console.write(" "); Console.hex(r.x3)
        Console.write(" "); Console.hex(r.x4)
        Console.write(" "); Console.hex(r.x5)
        Console.write("\n")
        #endif
        #if ABI_OBSERVE
        if entry == 0 || entry == 198 { return .indirect(entry) }
        #endif
        return .syscall
    }
}

#if arch(arm64)
extension Process {
    static func sysarch(_ r: inout UserFrame) -> ResultCode {
        switch UInt32(truncatingIfNeeded: r.x0) {
        case 0x100: // ARM64_GUARD_PAGE
            guard let range = UserSpace.read(r.x1, 16, {
                ($0.littleWord(at: 0), $0.littleWord(at: 8))
            }) else { return .error(14) }
            return UserSpace.guardBranches(range.0, range.1)
        case 0x200: // ARM64_GET_SVE_VL: CPACR_EL1.ZEN is disabled, no saved SVE state.
            return .error(22)
        default: return .error(22)
        }
    }
}
#elseif arch(x86_64)
extension Process {
    static func sysarch(_ r: inout UserFrame) -> ResultCode {
        let op = UInt32(truncatingIfNeeded: r.x0)
        switch op {
        case 129, 131, 136: // AMD64_SET_FSBASE, AMD64_SET_GSBASE, AMD64_SET_TLSBASE
            guard let base = UserSpace.read(r.x1, 8, { $0.littleWord(at: 0) }) else {
                return .error(14)
            }
            guard UserSpace.addressRange(base, 1) else { return .error(22) }
            if op == 131 { r.gsBase = base } else { r.tls = base }
            return .value(0)
        case 128, 130, 135:
            let base = op == 130 ? r.gsBase : r.tls
            let ok = UserSpace.write(r.x1, 8) { bytes in
                for i in 0..<8 { bytes[i] = UInt8(truncatingIfNeeded: base >> (i * 8)) }
            }
            return ok ? .value(0) : .error(14)
        default: return .error(22)
        }
    }
}
#endif
