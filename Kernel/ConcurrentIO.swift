#if hasFeature(Embedded)
import Synchronization

extension SMP {
    // The process directory has shared readers and a single ticketed
    // writer. The low two bits are the writer phase. Upper bits count
    // readers, including those queued during an exclusive mutation.
    // Publishing the next cohort before the next ticket can enter keeps
    // a burst of simultaneous traps out of the exclusive dispatch queue.
    private static let directory = Atomic<Int>(0)
    private static let closed = 1
    private static let exclusive = 2
    private static let reader = 4

    static func beginMutation() {
        let old = directory.bitwiseOr(closed, ordering: .acquiringAndReleasing).oldValue
        if old != 0 {
            while directory.load(ordering: .acquiring) != closed { smp_relax() }
        }
        directory.store(exclusive, ordering: .releasing)
    }

    static func endMutation() {
        _ = directory.bitwiseAnd(~(exclusive | closed), ordering: .releasing)
    }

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
    private static let next = Atomic<UInt>(0)
    private static let serving = Atomic<UInt>(0)

    static func metadata<T>(_ body: () -> T) -> T {
        let ticket = next.wrappingAdd(1, ordering: .relaxed).oldValue
        while serving.load(ordering: .acquiring) != ticket { smp_relax() }
        defer { serving.store(ticket &+ 1, ordering: .releasing) }
        return body()
    }

    // The metadata ticket serializes both transitions. A conflicting
    // operation redispatches before changing offsets or queue state.
    enum Object: Equatable {
        case inode(Int)
        case pair(Int)
    }
    private nonisolated(unsafe) static var owners = InlineArray<4, Object?>(repeating: nil)

    static func claim(_ object: Object, cpu: Int) -> Bool {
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
// of Scheduler.parallel. After all APs join, restore ordinary array access.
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
        return unsafe body(Self.storage.span.extracting(range))
    }
}
#endif
#endif
