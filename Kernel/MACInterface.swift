#if !hasFeature(Embedded)
import Synchronization
#endif

// Swift implementation of FreeBSD mac_ifoff. Interface checks apply to
// all processes, including root. Unloading discards the four tunables.
// Like the stock policy, no per-object label storage is required.
struct MACInterface: Sendable {
    var enabled: UInt32 = 1
    var loopback: UInt32 = 1
    var other: UInt32 = 0
    var bpf: UInt32 = 0 // Reserved until SwiftBSD has BPF receive queues.

    // One CPU, serialized syscalls. No interrupt handler accesses the
    // policy or calls the network stack. Host tests use a lock instead.
    #if hasFeature(Embedded)
    private nonisolated(unsafe) static var policy: MACInterface?
    static var active: MACInterface? {
        get { unsafe policy }
        set { unsafe policy = newValue }
    }
    #else
    private static let policy = Mutex<MACInterface?>(nil)
    static var active: MACInterface? {
        get { policy.withLock { $0 } }
        set { policy.withLock { $0 = newValue } }
    }
    #endif

    static func allows(loop: Bool) -> Bool {
        guard let p = active, p.enabled != 0 else { return true }
        return (loop ? p.loopback : p.other) != 0
    }
}
