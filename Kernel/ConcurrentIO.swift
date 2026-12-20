#if hasFeature(Embedded)
import Synchronization

extension SMP {
    // A phase-fair reader/writer lock for the live process directory.
    // Bits 0 and 1 close admission and mark exclusive access. Bits 2..4
    // count active readers or the next cohort queued behind the writer.
    // The remaining bits identify the next writer in FIFO order. At most
    // four CPUs hold or await grants, so wrap cannot alias a live ticket.
    private static let directory = Atomic<UInt64>(0)
    private static let issued = Atomic<UInt64>(0)
    private static let closed: UInt64 = 1
    private static let exclusive: UInt64 = 2
    private static let reader: UInt64 = 4
    private static let ordinal: UInt64 = 32

    static var writerGeneration: UInt64 { issued.load(ordering: .acquiring) }

    static func beginMutation() -> UInt64 {
        let ticket = issued.wrappingAdd(1, ordering: .relaxed).oldValue
        let turn = ticket &* ordinal
        if directory.compareExchange(expected: turn, desired: turn | exclusive,
                                     ordering: .acquiringAndReleasing).exchanged { return ticket }
        while directory.load(ordering: .acquiring) & ~(ordinal - 1) != turn { smp_relax() }
        // Only this writer can change the phase. Closing the gate first
        // bounds the drain even when other CPUs continuously issue calls.
        _ = directory.bitwiseOr(closed, ordering: .acquiringAndReleasing)
        while directory.load(ordering: .acquiring) != turn | closed { smp_relax() }
        directory.store(turn | exclusive, ordering: .releasing)
        return ticket
    }

    static func endMutation(_ ticket: UInt64) {
        var state = directory.load(ordering: .relaxed)
        while true {
            precondition(state & ~(ordinal - 1) == ticket &* ordinal && state & exclusive != 0)
            // Publish directory changes and admit waiting readers in
            // the same transition. The next writer must drain that cohort.
            let next = (state &+ ordinal) & ~(exclusive | closed)
            let change = directory.compareExchange(expected: state, desired: next, ordering: .releasing)
            if change.exchanged { return }
            state = change.original
        }
    }

    #if VM_CHECKS
    static var directoryReaders: UInt64 {
        (directory.load(ordering: .acquiring) & (ordinal - 1)) / reader
    }
    #endif

    static func borrowDirectory() -> Bool {
        var state = directory.load(ordering: .acquiring)
        while true {
            if state & closed != 0 {
                if state & exclusive != 0 { return false }
                // The previous cohort is draining. Wait until the next
                // writer actually enters before registering with it.
                smp_relax()
                state = directory.load(ordering: .acquiring)
                continue
            }
            let result = directory.compareExchange(expected: state, desired: state + reader,
                                                    ordering: .acquiringAndReleasing)
            if result.exchanged { break }
            state = result.original
        }
        if state & exclusive == 0 { return true }
        while true {
            let phase = directory.load(ordering: .acquiring)
            // Our count prevents the NEXT writer from gaining exclusive
            // access even if it has already closed admission.
            if phase & exclusive == 0 { return true }
            if phase & closed != 0 {
                returnDirectory()
                return false
            }
            smp_relax()
        }
    }

    static func returnDirectory() {
        _ = directory.wrappingSubtract(reader, ordering: .acquiringAndReleasing)
    }

    // An exclusive writer about to wait for user translations must first
    // cancel queued readers, which still own leases. They leave through
    // normal trap return and redispatch without touching the directory.
    static func drainLeases() {
        _ = directory.bitwiseOr(closed, ordering: .acquiringAndReleasing)
    }

    // A separate ticket protects open descriptions and inode metadata.
    // Never take the directory writer ticket from this scope. Do not hold
    // the metadata ticket across copyin, copyout or a wait for another inode.
    struct Ticket: ~Copyable, Sendable {
        private let next = Atomic<UInt>(0)
        private let serving = Atomic<UInt>(0)

        borrowing func callAsFunction<T>(_ body: () -> T) -> T {
            let ticket = next.wrappingAdd(1, ordering: .relaxed).oldValue
            while serving.load(ordering: .acquiring) != ticket { smp_relax() }
            defer { serving.store(ticket &+ 1, ordering: .releasing) }
            return body()
        }
    }

    // For an object with concurrent readers and ordered publication.
    // A reader never reacquires the turnstile to leave. A queued writer
    // can therefore close admission and wait for existing readers.
    struct Gate: ~Copyable, Sendable {
        private let turn = Ticket()
        private let readers = Atomic<Int>(0)

        borrowing func read<T>(_ body: () -> T) -> T {
            turn { _ = readers.wrappingAdd(1, ordering: .acquiringAndReleasing) }
            defer { _ = readers.wrappingSubtract(1, ordering: .acquiringAndReleasing) }
            return body()
        }

        borrowing func write<T>(_ body: () -> T) -> T {
            turn {
                while readers.load(ordering: .acquiring) != 0 { smp_relax() }
                return body()
            }
        }
    }

    struct Epoch: ~Copyable, Sendable {
        private let value = Atomic<UInt64>(0)
        var current: UInt64 { value.load(ordering: .acquiring) }
        borrowing func advance() { _ = value.wrappingAdd(1, ordering: .releasing) }
    }

    static let metadata = Ticket()
    static let framePool = Ticket()

    // Count work inside the unlocked portions of operations. One nibble per
    // class suffices for four CPUs. Diagnostic flags are sticky until reboot.
    private static let active = Atomic<UInt>(0)
    private static let overlap = Atomic<UInt>(0)
    static var observedOverlap: UInt64 { UInt64(overlap.load(ordering: .relaxed)) }

    enum Work: UInt {
        case translations = 1, diskRead = 16, diskWrite = 256, fileRead = 4096
    }

    static func started(_ work: Work) {
        let n = active.wrappingAdd(work.rawValue, ordering: .acquiringAndReleasing).oldValue
        var flags: UInt = 0
        if n & (15 * work.rawValue) != 0 {
            flags = work == .translations ? 1 : work == .diskRead ? 2 : work == .diskWrite ? 4 : 16
        }
        if work == .translations ? n >= 16 : n & 15 != 0 { flags |= 8 }
        if flags != 0 && overlap.load(ordering: .relaxed) & flags != flags {
            _ = overlap.bitwiseOr(flags, ordering: .relaxed)
        }
    }

    static func finished(_ work: Work) {
        _ = active.wrappingSubtract(work.rawValue, ordering: .releasing)
    }

    // The metadata ticket serializes both transitions. A conflicting
    // operation redispatches before changing offsets or queue state.
    enum Object: Equatable {
        case inode(Int)
        case native(UInt64)
        case pair(Int)
    }
    private nonisolated(unsafe) static var owners = InlineArray<4, Object?>(repeating: nil)

    static func claim(_ object: Object, cpu: Int) -> Bool {
        #if NATIVE_DISK
        if case .native(let number) = object, !NativeFiles.available(number, cpu: cpu) { return false }
        #endif
        precondition(unsafe owners[cpu] == nil)
        for i in 0..<4 where unsafe owners[i] == object { return false }
        unsafe owners[cpu] = object
        return true
    }

    #if SINGLE_USER && !MULTIUSER
    private struct Interval {
        var inode = -1
        var start: UInt64 = 0
        var stop: UInt64 = 0
    }

    private nonisolated(unsafe) static var last = InlineArray<4, Interval>(repeating: Interval())
    nonisolated(unsafe) private(set) static var overlapped = false

    // Called under the metadata ticket, using only the interval between
    // dropping the first ticket and requesting the second one.
    static func observeIO(_ cpu: Int, inode: Int, begin: UInt64, end: UInt64) {
        guard begin < end && !(unsafe overlapped) else { return }
        for i in 0..<4 where i != cpu {
            let previous = unsafe last[i]
            if inode != previous.inode && begin < previous.stop && previous.start < end {
                unsafe overlapped = true
            }
        }
        unsafe last[cpu] = Interval(inode: inode, start: begin, stop: end)
    }
    #endif

    static func release(_ object: Object, cpu: Int) {
        precondition(unsafe owners[cpu] == object)
        unsafe owners[cpu] = nil
    }
}

#if !STORAGE
// A separate backing store lets the legacy VFS borrow its entire Table
// without aliasing bytes owned by another CPU. Pin it only for the lifetime
// of Scheduler.run. After all APs join, restore ordinary array access.
struct VolatilePayload {
    #if XFCE
    private typealias Storage = InlineArray<16777216, UInt8>
    #elseif NATIVE_DISK
    private typealias Storage = InlineArray<8388608, UInt8>
    #else
    private typealias Storage = InlineArray<2097152, UInt8>
    #endif
    private nonisolated(unsafe) static var storage = Storage(repeating: 0)
    private nonisolated(unsafe) static var live: UnsafeMutableBufferPointer<UInt8>?

    static func pin<T>(_ body: () -> T) -> T {
        var bytes = unsafe storage.mutableSpan
        return bytes.withUnsafeMutableBufferPointer { buffer in
            unsafe live = buffer
            defer { unsafe live = nil }
            return body()
        }
    }

    static func address(_ offset: Int, _ count: Int) -> UInt64 {
        let buffer = unsafe live!
        precondition(offset >= 0 && count > 0 && offset <= buffer.count - count)
        return UInt64(UInt(bitPattern: buffer.baseAddress!)) + UInt64(offset)
    }

    func store(_ bytes: Span<UInt8>, at offset: Int) {
        func copy(_ output: inout MutableSpan<UInt8>) {
            UserSpace.copy(bytes, into: &output, at: offset)
        }
        if let buffer = unsafe Self.live {
            var span = unsafe buffer.mutableSpan
            copy(&span)
        } else {
            var span = unsafe Self.storage.mutableSpan
            copy(&span)
        }
    }

    subscript(_ i: Int) -> UInt8 {
        get {
            if let buffer = unsafe Self.live { return unsafe buffer[i] }
            return unsafe Self.storage[i]
        }
        nonmutating set {
            if let buffer = unsafe Self.live { unsafe buffer[i] = newValue }
            else { unsafe Self.storage[i] = newValue }
        }
    }

    func withBytes<T>(_ range: Range<Int>, _ body: (Span<UInt8>) -> T) -> T {
        if let buffer = unsafe Self.live {
            return unsafe body(buffer.span.extracting(range))
        }
        // Borrow the static storage in place. A value read can give
        // even an unrelated caller an 8 MiB temporary on amd64.
        var bytes = unsafe Self.storage.mutableSpan
        return bytes.withUnsafeMutableBufferPointer { buffer in
            unsafe body(buffer.span.extracting(range))
        }
    }
}
#endif
#endif
