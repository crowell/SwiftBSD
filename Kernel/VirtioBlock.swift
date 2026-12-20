#if VIRTIO && (STORAGE || NATIVE_DISK)
// One boot disk or a legacy virtio data device. No user or filesystem
// pointers enter a DMA descriptor. Shared grants use CPU-owned buffers.
enum VirtioBlock {
    private static let header = VirtioDMA.storage + 65536
    private static let payload = header + 4096
    #if STORAGE
    private static let expectedSectors: UInt64 = DataVolume.sectors
    #endif
    private enum Command: UInt64 { case read = 0, write = 1, flush = 4, identify = 8 }

    private struct Driver {
        var device = VirtioDevice()
        var queue = VirtQueue()
        var capacity: UInt64 = 0
        var firstSector: UInt64 = 0

        #if NATIVE_DISK
        #if arch(x86_64) && hasFeature(Embedded)
        var intel: IntelDisk?
        #endif
        var root: NativeGPT?
        var attempted = false
        mutating func attach() -> NativeGPT? {
            if !attempted {
                attempted = true
                _ = start()
            }
            return root
        }
        #endif

        mutating func fail(_ why: StaticString) -> Bool {
            // Never recycle a buffer after a timeout or invalid completion.
            capacity = 0
            #if NATIVE_DISK
            root = nil
            #if arch(x86_64) && hasFeature(Embedded)
            intel?.stop()
            #endif
            #endif
            device.stop()
            Console.write("block: "); Console.write(why); Console.write("\n")
            return false
        }

        mutating func start() -> Bool {
            if capacity != 0 { return true }
            #if NATIVE_DISK && arch(x86_64) && hasFeature(Embedded)
            guard let path = UserSpace.bootStorage() else { return fail("unsupported EFI disk path") }
            if path.transport != .virtio {
                intel = IntelDisk(path)
                Console.write(path.transport == .ahci ? "AHCI SATA" : "NVMe")
                Console.write(" boot controller "); Console.hex(UInt64(path.selector))
                Console.write(" unit "); Console.hex(UInt64(path.unit)); Console.write("\n")
                guard let count = intel?.start() else { return fail("controller initialization failed") }
                return mount(count)
            }
            #endif
            return startVirtio()
        }

        mutating func startVirtio() -> Bool {
            // Inspect RO and require FLUSH. Legacy devices have no FEATURES_OK.
            guard device.open(kind: .block, supported: 0x220, required: 0x200),
                  device.features & 0x20 == 0 else { return fail("no writable device with flush support") }
            var size: UInt64 = 0
            for i in 0..<8 { size |= UInt64(device.configByte(UInt32(i))) << (i * 8) }
            #if NATIVE_DISK
            guard size >= 1024, size < 1 << 48 else { return fail("invalid disk capacity") }
            #elseif PACKAGES && XFCE
            guard DataVolume.supported(size) || InstalledDisk.supported(size) else {
                return fail("wrong desktop disk capacity")
            }
            #else
            guard size == expectedSectors else { return fail("wrong disk capacity") }
            #endif
            guard queue.setup(device, index: 0, dma: VirtioDMA.storage), device.start() else {
                return fail("queue setup failed")
            }
            #if NATIVE_DISK
            VirtioDMA.withBytes(payload, 20) { $0.update(repeating: 0) }
            guard issue(.identify, 0, 20) else { return false }
            var correct = false
            VirtioDMA.withBytes(payload, 20) {
                correct = $0[13] == 0 && $0.span.extracting(0..<13).equals("SwiftBSD-root")
            }
            guard correct else { return fail("unexpected root disk serial") }
            return mount(size)
            #else
            #if PACKAGES && XFCE
            // Installed disks need no serial. Raw disks of the same size
            // must still present both the volume identity and the serial.
            guard issue(.read, 0, InstalledDisk.prefixBytes) else { return false }
            var raw = false, installed = false
            VirtioDMA.withBytes(payload, InstalledDisk.prefixBytes) {
                raw = DataVolume.supported(size) &&
                    DataVolume.validIdentity($0.span.extracting(0..<512), sectors: size)
                if !raw { installed = InstalledDisk.valid(&$0, sectors: size) }
            }
            if !raw {
                guard installed else { return fail("invalid desktop disk or GPT") }
                guard issue(.read, InstalledDisk.start, 512) else { return false }
                let length = size - InstalledDisk.overhead
                var matches = false
                VirtioDMA.withBytes(payload, 512) {
                    matches = DataVolume.validIdentity($0.span, sectors: length)
                }
                guard matches else { return fail("invalid data partition identity") }
                firstSector = InstalledDisk.start
                capacity = length
                return true
            }
            #endif
            VirtioDMA.withBytes(payload, 20) { $0.update(repeating: 0) }
            guard issue(.identify, 0, 20) else { return false }
            var matches = false
            VirtioDMA.withBytes(payload, 20) {
                #if PACKAGES && XFCE
                matches = $0[13] == 0 && $0.span.extracting(0..<13).equals("SwiftBSD-pkg3")
                #elseif PACKAGES
                matches = $0[13] == 0 && $0.span.extracting(0..<13).equals("SwiftBSD-pkg2")
                #else
                matches = $0[13] == 0 && $0.span.extracting(0..<13).equals("SwiftBSD-data")
                #endif
            }
            guard matches else { return fail("unexpected disk serial") }
            capacity = size
            return true
            #endif
        }

        #if NATIVE_DISK
        mutating func mount(_ size: UInt64) -> Bool {
            var primary: NativeGPT?, backup: NativeGPT?
            guard issue(.read, 1, NativeGPT.length) else { return false }
            VirtioDMA.withBytes(payload, NativeGPT.length) {
                primary = NativeGPT($0.span, capacity: size, backup: false)
            }
            guard issue(.read, size - 33, NativeGPT.length) else { return false }
            VirtioDMA.withBytes(payload, NativeGPT.length) {
                backup = NativeGPT($0.span, capacity: size, backup: true)
            }
            guard let layout = primary, layout == backup else { return fail("invalid root disk GPT") }
            #if arch(x86_64) && hasFeature(Embedded)
            guard let path = UserSpace.bootStorage(), path.matches(layout) else {
                return fail("root partition differs from EFI boot device")
            }
            #endif
            #if PACKAGES && XFCE
            if layout.packageSectors != 0 {
                guard DataVolume.supported(layout.packageSectors),
                      issue(.read, layout.packages, 512) else { return fail("missing package partition") }
                var correct = false
                VirtioDMA.withBytes(payload, 512) {
                    correct = DataVolume.validIdentity($0.span, sectors: layout.packageSectors)
                }
                guard correct else { return fail("invalid package partition") }
                firstSector = layout.packages
                capacity = layout.packageSectors
            }
            #endif
            root = layout
            return true
        }
        #endif

        mutating func issue(_ command: Command, _ sector: UInt64, _ length: Int,
                            also second: UInt64? = nil, absolute: Bool = false) -> Bool {
            #if NATIVE_DISK && arch(x86_64) && hasFeature(Embedded)
            if intel != nil {
                let cmd: IntelDisk.Command
                switch command {
                case .read: cmd = .read
                case .write: cmd = .write
                case .flush: cmd = .flush
                case .identify: return fail("unexpected identify")
                }
                let base = absolute || command == .flush ? 0 : firstSector
                guard second == nil,
                      intel?.issue(cmd, sector: sector + base, length: length, payload: payload) == true
                else { return fail("controller I/O failure") }
                return true
            }
            #endif
            let input = command == .read || command == .identify
            let count = second == nil ? 1 : 2
            // VirtQueue can own two independent write heads, but this
            // driver and the UFS commit path still serialize writes and
            // flushes. Do not submit paired writes through this shared DMA
            // payload until transaction and completion ownership is defined.
            precondition(count == 1 || (command == .read && length <= 65536))
            for i in 0..<count {
                let request = header + UInt64(i) * 32
                let buffer = payload + UInt64(i) * 65536
                VirtioDMA.withBytes(request, 17) {
                    $0.storeWord(command.rawValue, at: 0) // type + zero I/O priority
                    // firstSector remains zero for physical probe reads.
                    // Translate both heads of a paired volume read.
                    let base = !absolute && (command == .read || command == .write) ? firstSector : 0
                    $0.storeWord(base + (i == 0 ? sector : second!), at: 8)
                    $0[16] = 255
                }
                guard queue.request(header: request, data: buffer, length: UInt32(length),
                                    writable: input, paired: i != 0) else { return fail("invalid request") }
            }
            var remaining = count
            queue.notify(device)
            let started = clock_ticks()
            // An expanded snapshot can dirty several GiB of host data.
            // A host flush or delayed allocation on a sparse copy can
            // exceed five seconds under load. Bound the wait even then.
            #if PACKAGES && XFCE
            let seconds: UInt64 = capacity > expectedSectors ? 30 : 5
            #else
            let seconds: UInt64 = 5
            #endif
            let limit = min(SystemInfo.frequency, 16_000_000_000) * seconds
            // Under HVF ten million polls can finish before a host flush
            // completes. Use elapsed ticks for the deadline. Keep a separate
            // bounded fallback only when the hardware clock stops advancing.
            var last = started
            var stalled = 0
            var i = 0
            while stalled < 10_000 {
                if let result = queue.pop() {
                    // The device may finish either head first. pop()
                    // rejects duplicates and unsubmitted descriptor IDs.
                    guard result.id == 0 || (result.id == 3 && count == 2) else { return fail("invalid head") }
                    let request = header + (result.id == 0 ? 0 : 32)
                    var status: UInt8 = 255
                    VirtioDMA.withBytes(request + 16, 1) { status = $0[0] }
                    guard status == 0, result.length == (input ? length + 1 : 1)
                    else { return fail("invalid completion or I/O error") }
                    remaining -= 1
                    if remaining == 0 { return true }
                    continue
                }
                if queue.failed { return fail("invalid used ring") }
                i += 1
                if i == 1024 {
                    let now = clock_ticks()
                    if limit > 0 && now &- started >= limit { break }
                    stalled = now == last || limit == 0 ? stalled + 1 : 0
                    last = now
                    i = 0
                }
                virtio_pause()
            }
            Console.write("virtio-blk: command "); Console.hex(command.rawValue)
            Console.write(" sector "); Console.hex(sector)
            Console.write(" elapsed ticks "); Console.hex(clock_ticks() &- started)
            Console.write("\n")
            return fail("request timed out")
        }
    }

    nonisolated(unsafe) private static var disk = Driver()
    static var sectors: UInt64 { unsafe disk.capacity }
    #if NATIVE_DISK
    enum Storage { case virtio, ahci, nvme }
    static var transport: Storage {
        #if arch(x86_64) && hasFeature(Embedded)
        if let intel = unsafe disk.intel {
            return intel.path.transport == .ahci ? .ahci : .nvme
        }
        #endif
        return .virtio
    }
    // A native disk can have a root without a separate data volume.
    static var rootAttached: Bool { unsafe disk.root != nil }
    static func attachRoot() -> NativeGPT? { unsafe disk.attach() }
    static func start() -> Bool { attachRoot() != nil && sectors != 0 }
    static func disconnect() { _ = unsafe disk.fail("root identity mismatch") }

    private static func rootSector(_ sector: UInt64, _ length: Int) -> UInt64? {
        guard let root = unsafe disk.root, length > 0, length <= 131072,
              length % 512 == 0, sector < root.sectors,
              UInt64(length / 512) <= root.sectors - sector else { return nil }
        return root.start + sector
    }

    #if hasFeature(Embedded)
    // Under a shared directory grant, legacy requests cannot enter. The
    // ring ticket covers publication and reaping, never a payload copy or
    // wait for completion. Any CPU can return a chain to its original owner.
    private static let ring = SMP.Ticket()
    private struct Completion {
        var expected: UInt32 = 0
        var work: SMP.Work?
        var done = false
    }
    nonisolated(unsafe) private static var pending = InlineArray<7, Completion>(repeating: Completion())

    static var independentRoot: Bool {
        ring { unsafe disk.root != nil && disk.queue.count >= 12 }
    }

    private static func requestAddress(_ cpu: Int) -> UInt64 { header + 128 + UInt64(cpu) * 32 }
    private static func bufferAddress(_ cpu: Int) -> UInt64 { payload + 131072 * UInt64(cpu + 1) }

    private static func failRing(_ message: StaticString) -> Bool {
        for i in 0..<7 {
            if let work = unsafe pending[i].work { SMP.finished(work) }
            unsafe pending[i] = Completion()
        }
        return unsafe disk.fail(message)
    }

    private static func reap(_ cpu: Int) -> Bool? {
        guard unsafe disk.root != nil else { return false }
        if let used = unsafe disk.queue.pop() {
            let owner = Int(used.id / 3)
            guard used.id % 3 == 0, owner < 7, unsafe !pending[owner].done,
                  unsafe pending[owner].expected != 0 && pending[owner].expected == used.length
            else { return failRing("unexpected independent completion") }
            var status: UInt8 = 255
            VirtioDMA.withBytes(requestAddress(owner) + 16, 1) { status = $0[0] }
            guard status == 0 else { return failRing("independent I/O error") }
            if let work = unsafe pending[owner].work { SMP.finished(work) }
            unsafe pending[owner].work = nil
            unsafe pending[owner].done = true
        }
        if unsafe disk.queue.failed { return failRing("invalid independent ring") }
        guard unsafe pending[cpu].done else { return nil }
        unsafe pending[cpu] = Completion()
        return true
    }

    private static func publish(_ cpu: Int, _ command: Command, _ sector: UInt64,
                                _ n: Int, buffer: UInt64) -> Bool {
        let input = command == .read
        let request = requestAddress(cpu)
        guard unsafe disk.root != nil else { return false }
        let lba: UInt64
        if command == .flush { lba = 0 }
        else if let absolute = rootSector(sector, n) { lba = absolute }
        else { return false }
        precondition(unsafe pending[cpu].expected == 0)
        VirtioDMA.withBytes(request, 17) {
            $0.storeWord(command.rawValue, at: 0)
            $0.storeWord(lba, at: 8)
            $0[16] = 255
        }
        guard unsafe disk.queue.submitBlock(cpu: cpu, header: request, data: buffer,
                                           length: UInt32(n), writable: input)
        else { return failRing("invalid independent request") }
        // The three validation reads have a single issuer. Do not
        // count them as overlapping work from independent callers.
        let work: SMP.Work? = n == 0 || cpu >= 4 ? nil : input ? .diskRead : .diskWrite
        unsafe pending[cpu] = Completion(expected: input ? UInt32(n + 1) : 1, work: work)
        if let work { SMP.started(work) }
        return true
    }

    private static func submit(_ cpu: Int, _ command: Command, _ sector: UInt64, _ n: Int) -> Bool {
        guard ring({
            guard publish(cpu, command, sector, n, buffer: bufferAddress(cpu)) else { return false }
            unsafe disk.queue.notify(disk.device)
            return true
        }) else { return false }
        return waitForCompletion(cpu)
    }

    // The coordinator still needs its ordinary buffer for allocation
    // checks and superblock I/O. Stage each immutable data block separately
    // within the device's reserved 4 MiB arena.
    private static func staged(_ cpu: Int) -> UInt64 { payload + 6 * 131072 + UInt64(cpu) * 65536 }

    // These intervals hold kernel copies, never live DMA descriptors.
    // The first MiB of payload includes all transfer and staging buffers.
    // Four 512 KiB intervals still end before the network arena.
    static let intervalBytes = 512 * 1024
    private static func interval(_ slot: Int) -> UInt64 {
        precondition(slot >= 0 && slot < 4)
        let start = staged(0) + 4 * 65536 + UInt64(slot * intervalBytes)
        precondition(start + UInt64(intervalBytes) <= VirtioDMA.network)
        return start
    }

    static func bufferWrite(_ slot: Int, offset: Int, from bytes: Span<UInt8>) {
        precondition(slot == smp_cpu_id() && offset >= 0 && bytes.count <= intervalBytes - offset)
        VirtioDMA.withBytes(interval(slot) + UInt64(offset), bytes.count) { target in
            if bytes.count % 512 == 0 { copy(bytes, into: &target) }
            else { for i in 0..<bytes.count { target[i] = bytes[i] } }
        }
    }

    static func withBufferedWrite(_ slot: Int, offset: Int, count: Int, _ body: (Span<UInt8>) -> Void) {
        precondition(slot >= 0 && slot < 4 && offset >= 0 && count > 0 && count <= intervalBytes - offset)
        VirtioDMA.withBytes(interval(slot) + UInt64(offset), count) { body($0.span) }
    }

    static func stage(_ cpu: Int, _ bytes: Span<UInt8>) {
        precondition(cpu == smp_cpu_id() && bytes.count > 0 && bytes.count <= 65536)
        VirtioDMA.withBytes(staged(cpu), bytes.count) { copy(bytes, into: &$0) }
    }

    // A member lends its idle head and its staged bytes until the last
    // completion. Other CPUs can still submit and reap unrelated reads.
    static func submitWrites(_ sectors: InlineArray<4, UInt64>, _ counts: InlineArray<4, Int>) -> Bool {
        guard ring({
            guard unsafe disk.root != nil else { return false }
            for i in 0..<4 where sectors[i] != 0 {
                guard counts[i] > 0, counts[i] <= 65536,
                      rootSector(sectors[i], counts[i]) != nil else { return false }
            }
            for i in 0..<4 where sectors[i] != 0 {
                guard publish(i, .write, sectors[i], counts[i], buffer: staged(i)) else { return false }
            }
            unsafe disk.queue.notify(disk.device)
            return true
        }) else { return false }
        for i in 0..<4 where sectors[i] != 0 {
            guard waitForCompletion(i) else { return false }
        }
        return true
    }

    private static func waitForCompletion(_ cpu: Int) -> Bool {
        let start = clock_ticks(), limit = min(SystemInfo.frequency, 16_000_000_000) * 30
        var last = start, stalled = 0
        while true {
            for _ in 0..<1024 {
                if let result = ring({ reap(cpu) }) { return result }
                for _ in 0..<8 { virtio_pause() }
            }
            let now = clock_ticks()
            stalled = now == last || limit == 0 ? stalled + 1 : 0
            last = now
            if stalled >= 10_000 || (limit != 0 && now &- start >= limit) {
                return ring { reap(cpu) ?? failRing("independent request timed out") }
            }
        }
    }

    // The sole volume writer owns these three heads and the spare
    // 128 KiB between the ordinary CPU buffers and staged writes until
    // copyout. Other CPUs can still reap completions or issue a flush.
    // Return nil only before publication, to select sequential reads.
    static func readRootGroup(_ first: UInt64, _ second: UInt64, _ third: UInt64,
                              _ pair: inout MutableSpan<UInt8>, _ data: inout MutableSpan<UInt8>) -> Bool? {
        let base = payload + 5 * 131072
        let n = data.count
        guard pair.count == 1024, n > 0, n <= 131072 - 1024, n % 512 == 0 else { return false }
        let sent: Bool? = ring {
            guard unsafe disk.queue.count >= 21 else { return nil }
            // Validate every range before publishing any descriptor.
            guard rootSector(first, 512) != nil, rootSector(second, 512) != nil,
                  rootSector(third, n) != nil,
                  publish(4, .read, first, 512, buffer: base),
                  publish(5, .read, second, 512, buffer: base + 512),
                  publish(6, .read, third, n, buffer: base + 1024) else { return false }
            unsafe disk.queue.notify(disk.device)
            return true
        }
        guard let sent else { return nil }
        guard sent, waitForCompletion(4), waitForCompletion(5), waitForCompletion(6) else { return false }
        VirtioDMA.withBytes(base, 1024) { copy($0.span, into: &pair) }
        VirtioDMA.withBytes(base + 1024, n) { copy($0.span, into: &data) }
        return true
    }

    static func independentRead(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        let cpu = Int(smp_cpu_id())
        guard submit(cpu, .read, sector, bytes.count) else { return false }
        VirtioDMA.withBytes(bufferAddress(cpu), bytes.count) { copy($0.span, into: &bytes) }
        return true
    }

    static func independentWrite(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        let cpu = Int(smp_cpu_id())
        guard bytes.count > 0, bytes.count <= 131072, bytes.count % 512 == 0 else { return false }
        VirtioDMA.withBytes(bufferAddress(cpu), bytes.count) { copy(bytes, into: &$0) }
        return submit(cpu, .write, sector, bytes.count)
    }

    static func independentFlush() -> Bool { submit(Int(smp_cpu_id()), .flush, 0, 0) }
    #endif

    static func readRoot(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        guard let lba = rootSector(sector, bytes.count),
              unsafe disk.issue(.read, lba, bytes.count, absolute: true) else { return false }
        VirtioDMA.withBytes(payload, bytes.count) { data in
            copy(data.span, into: &bytes)
        }
        return true
    }

    static func writeRoot(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        guard let lba = rootSector(sector, bytes.count) else { return false }
        VirtioDMA.withBytes(payload, bytes.count) { data in
            copy(bytes, into: &data)
        }
        return unsafe disk.issue(.write, lba, bytes.count, absolute: true)
    }

    static func flushRoot() -> Bool {
        guard unsafe disk.root != nil else { return false }
        return unsafe disk.issue(.flush, 0, 0)
    }
    #else
    static func start() -> Bool { unsafe disk.start() }
    #endif

    private static func valid(_ sector: UInt64, _ size: Int) -> Bool {
        size > 0 && size <= 65536 && size % 512 == 0 &&
        sector < sectors && UInt64(size / 512) <= sectors - sector
    }

    // valid() accepts complete sectors only. Copy their contents in
    // bounded words to avoid a byte-at-a-time loop over the DMA buffer.
    private static func copy(_ source: Span<UInt8>, into target: inout MutableSpan<UInt8>) {
        precondition(source.count == target.count && source.count % 512 == 0)
        let input = source.bytes
        var output = target.mutableBytes
        var i = 0
        while i < source.count {
            let word = input.load(fromByteOffset: i, as: UInt128.self)
            output.storeBytes(of: word, toByteOffset: i, as: UInt128.self)
            i += 16
        }
    }

    static func read(_ sector: UInt64, into bytes: inout MutableSpan<UInt8>) -> Bool {
        guard valid(sector, bytes.count), unsafe disk.issue(.read, sector, bytes.count) else { return false }
        VirtioDMA.withBytes(payload, bytes.count) { data in
            copy(data.span, into: &bytes)
        }
        return true
    }

    #if PACKAGES && XFCE
    // nil requests the sequential fallback on a four-entry legacy ring.
    // Data never aliases a pending request. Read the entire sector padding
    // and compare it in place before deciding whether the copy is needed.
    static func readAndMirror(_ sector: UInt64, comparing other: UInt64,
                         into bytes: inout MutableSpan<UInt8>) -> Bool? {
        guard unsafe disk.queue.count >= 6 else { return nil }
        guard valid(sector, bytes.count), valid(other, bytes.count),
              unsafe disk.issue(.read, sector, bytes.count, also: other) else { return false }
        var equal = false
        VirtioDMA.withBytes(payload, bytes.count) { primary in
            copy(primary.span, into: &bytes)
            VirtioDMA.withBytes(payload + 65536, bytes.count) { secondary in
                equal = DataVolume.same(primary.span, secondary.span)
            }
        }
        return equal || write(other, from: bytes.span)
    }
    #endif

    static func write(_ sector: UInt64, from bytes: Span<UInt8>) -> Bool {
        guard sector > 0, valid(sector, bytes.count) else { return false }
        VirtioDMA.withBytes(payload, bytes.count) { data in
            copy(bytes, into: &data)
        }
        return unsafe disk.issue(.write, sector, bytes.count)
    }

    static func flush() -> Bool {
        guard sectors != 0 else { return false }
        return unsafe disk.issue(.flush, 0, 0)
    }
}
#endif
