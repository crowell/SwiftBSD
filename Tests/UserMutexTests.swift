import Synchronization

struct UserFrame {
    var x0: UInt64 = 0, x1: UInt64 = 0, x2: UInt64 = 0, x3: UInt64 = 0
    var x4: UInt64 = 0, x5: UInt64 = 0, x8: UInt64 = 0
}
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }

enum Platform { static let virtual = false; static let firmwareMemory: UInt64 = 6 << 30 }

private let counter = Mutex<UInt64>(50_000)
func clock_ticks() -> UInt64 { counter.withLock { $0 } }
func clock_frequency() -> UInt64 { 1_000_000 }
func clock_wait(_ deadline: UInt64) -> UInt64 { fatalError("blocked the scheduler") }
func cpu_random() -> UInt64 { 1 }
func clock_rtc() -> UInt64 {
    #if arch(x86_64)
    return 0x0220_0001_0100_0000
    #else
    return 946684800
    #endif
}
extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(self[offset + i]) << (8 * i) }
        return v
    }
    func equals(_ text: String) -> Bool {
        let b = Array(text.utf8)
        if count != b.count { return false }
        for i in b.indices where self[i] != b[i] { return false }
        return true
    }
}
extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}
enum UserSpace {
    static let pidMax: UInt64 = 17
    private static let wireLimit = Mutex<UInt64>(512)
    static var maxUserWired: UInt64 {
        get { wireLimit.withLock { $0 } }
        set { wireLimit.withLock { $0 = newValue } }
    }
    private static let memory = Mutex([UInt8](repeating: 0, count: 4096))
    static func accessible(_ va: UInt64, _ size: UInt64, writing: Bool = false) -> Bool {
        let end: UInt64 = writing ? 3584 : 4096
        return va > 0 && va < end && size <= end - va
    }
    static func read<T>(_ va: UInt64, _ n: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard accessible(va, n) else { return nil }
        let page = memory.withLock { $0 }
        return body(page.span.extracting(Int(va)..<Int(va + n)))
    }
    static func write(_ va: UInt64, _ n: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard accessible(va, n, writing: true) else { return false }
        memory.withLock { page in
            let range = Int(va)..<Int(va + n)
            var part = Array(page[range])
            var span = part.mutableSpan
            body(&span)
            page.replaceSubrange(range, with: part)
        }
        return true
    }
    static func put(_ at: UInt64, _ value: UInt64) {
        precondition(write(at, 8) { $0.storeWord(value, at: 0) })
    }
    static func get(_ at: UInt64) -> UInt64 { read(at, 8) { $0.littleWord(at: 0) }! }
}

// Wake in slot order and resume only when explicitly scheduled. This lets a
// different thread acquire a released lock before WAKE2 or before retry.
private struct Threads {
    var waiters = Array(repeating: UserMutex(), count: 4)
    var blocked = Array(repeating: false, count: 4)
    var frames = Array(repeating: UserFrame(), count: 4)
    mutating func run(_ i: Int, _ op: UInt64, _ at: UInt64, _ val: UInt64 = 0,
                      _ extra: UInt64 = 0, _ timeout: UInt64 = 0) -> ResultCode? {
        precondition(!blocked[i] && waiters[i].key == nil)
        frames[i] = UserFrame(x0: at, x1: op, x2: val, x3: extra, x4: timeout, x8: 454)
        return retry(i)
    }
    mutating func retry(_ i: Int, error: UInt64? = nil) -> ResultCode? {
        var waiter = waiters[i]
        if let error {
            precondition(blocked[i])
            blocked[i] = false
            waiter.interrupt(error)
        }
        precondition(!blocked[i])
        let result = waiter.call(frames[i], tid: 100_000 + UInt64(i)) { key, n in
            var count = 0
            for slot in blocked.indices where blocked[slot] && waiters[slot].key == key {
                if count < n { blocked[slot] = false }
                count += 1
            }
            return count
        }
        blocked[i] = result == nil
        precondition((waiter.key != nil) == blocked[i] && (blocked[i] || waiter.deadline == nil))
        waiters[i] = waiter
        return result
    }
}

@main
struct UserMutexTests {
    static func main() {
        SystemInfo.start()
        let lock: UInt64 = 64, cv: UInt64 = 96, sem: UInt64 = 128, rw: UInt64 = 160
        let time: UInt64 = 256, word: UInt64 = 320, vector: UInt64 = 352
        let bit: UInt64 = 0x8000_0000
        var t = Threads()

        // Join waits use long. UINT compares only the low half of memory.
        UserSpace.put(word, 1 << 32 | 7)
        precondition(t.run(0, 2, word, 7) == .value(0))
        precondition(t.run(0, 2, word, 1 << 32 | 7) == nil)
        precondition(t.waiters[0].key == UserMutex.Key(word))
        precondition(t.run(1, 11, word, 7) == nil && t.run(2, 15, word, 7) == nil)
        precondition(t.run(3, 3, word, 1) == .value(0) && t.blocked[1] && t.blocked[2])
        precondition(t.retry(0) == .value(0))
        UserSpace.put(vector, word + 8)
        UserSpace.put(vector + 8, word)
        precondition(t.run(0, 21, vector, 2) == .value(0))
        precondition(t.retry(1) == .value(0) && t.retry(2) == .value(0))

        // A user-space unlock can race another successful user-space CAS.
        precondition(t.run(0, 4, lock) == .value(0) && t.run(1, 4, lock) == .error(16))
        precondition(t.run(1, 6, lock) == .error(1) && t.run(1, 17, lock) == nil)
        precondition(t.run(2, 5, lock) == nil && UserSpace.get(lock) == bit | 100_000)
        UserSpace.put(lock, 100_003)
        precondition(t.run(0, 22, lock) == .value(0) && UserSpace.get(lock) == bit | 100_003)
        precondition(t.blocked[1] && t.blocked[2])
        UserSpace.put(lock, 0)
        precondition(t.run(3, 22, lock) == .value(0) && UserSpace.get(lock) == bit)
        precondition(t.retry(1) == .value(0) && UserSpace.get(lock) == bit)
        precondition(t.run(1, 5, lock) == .value(0) && t.run(1, 6, lock) == .value(0))
        precondition(t.retry(2) == .value(0) && UserSpace.get(lock) == 100_002)

        precondition(t.run(0, 8, cv, 0, lock) == .error(1) && UserSpace.get(cv) == 0)
        precondition(t.run(2, 8, cv, 0, lock) == nil && UserSpace.get(lock) == 0)
        precondition(t.run(1, 5, lock) == .value(0) && t.run(1, 8, cv, 0, lock) == nil)
        precondition(t.run(3, 16, cv, 1) == .value(0) && t.blocked[1])
        precondition(t.run(3, 9, cv) == .value(0) && UserSpace.get(cv) == 1)
        precondition(t.retry(1) == .value(0) && t.run(3, 10, cv) == .value(0))
        precondition(t.retry(2) == .value(0) && UserSpace.get(cv) == 0)

        // A timeout in the past still releases the mutex. An invalid
        // timeout must leave both the mutex and the CV untouched.
        precondition(t.run(0, 5, lock) == .value(0))
        precondition(t.run(0, 8, cv, 10, lock, time) == .error(22))
        precondition(UserSpace.get(lock) == 100_000)
        precondition(t.run(0, 8, cv, 8, lock, time) == .error(60))
        precondition(UserSpace.get(lock) == 0 && UserSpace.get(cv) == 0)
        UserSpace.put(time, 946684801)
        UserSpace.put(time + 16, 1)
        precondition(t.run(0, 5, lock) == .value(0) && t.run(0, 8, cv, 8, lock, time) == nil)
        precondition(t.waiters[0].deadline == 1_050_000 && UserSpace.get(cv) == 1)
        precondition(t.retry(0, error: 60) == .error(60) && UserSpace.get(cv) == 0)

        UserSpace.put(time, 1)
        UserSpace.put(time + 16, 0)
        precondition(t.run(1, 23, sem, 0, 40, time) == nil && UserSpace.get(sem) == bit)
        counter.withLock { $0 += 250_000 }
        precondition(t.retry(1, error: 4) == .error(4))
        precondition(UserSpace.get(time + 24) == 0 && UserSpace.get(time + 32) == 750_000_000)
        precondition(t.run(1, 23, sem) == nil && t.run(2, 23, sem) == nil)
        UserSpace.put(sem, bit | 2)
        precondition(t.run(0, 24, sem) == .value(0) && UserSpace.get(sem) == bit | 2)
        precondition(t.run(0, 24, sem) == .value(0) && UserSpace.get(sem) == 2)
        precondition(t.retry(1) == .value(0) && t.retry(2) == .value(0))
        precondition(t.run(0, 23, sem) == .value(0) && UserSpace.get(sem) == 2)

        // Losing the acquisition race must not restart a relative timeout.
        // A signal racing the next wake still leaves a winner for the lock.
        precondition(t.run(0, 5, lock) == .value(0) && t.run(1, 5, lock, 0, 0, time) == nil)
        precondition(t.run(0, 6, lock) == .value(0) && t.run(2, 5, lock) == .value(0))
        counter.withLock { $0 += 100 }
        precondition(t.retry(1) == nil && t.waiters[1].deadline == 1_300_000)
        precondition(t.run(2, 6, lock) == .value(0))
        t.waiters[1].interrupt(4)
        precondition(t.retry(1) == .value(0) && UserSpace.get(lock) == 100_001)
        precondition(t.run(1, 6, lock) == .value(0))

        precondition(t.run(0, 12, rw) == .value(0) && t.run(1, 13, rw) == nil)
        precondition(t.run(2, 12, rw) == nil && UserSpace.get(rw + 8) == 1 << 32 | 1)
        precondition(t.run(0, 14, rw) == .value(0) && t.retry(1) == .value(0) && t.blocked[2])
        precondition(t.run(1, 14, rw) == .value(0) && t.retry(2) == .value(0))
        precondition(t.run(3, 13, rw) == nil && t.run(1, 12, rw) == nil)
        precondition(t.retry(3, error: 4) == .error(4) && t.retry(1) == .value(0))
        precondition(UserSpace.get(rw) == 2 && UserSpace.get(rw + 8) == 0)
        precondition(t.run(1, 14, rw) == .value(0) && t.run(2, 14, rw) == .value(0))
        precondition(t.run(2, 14, rw) == .error(1))

        UserSpace.put(time, 0)
        UserSpace.put(time + 8, 1)
        precondition(t.run(0, 15, word, 7, 0, time) == nil && t.waiters[0].deadline == clock_ticks() + 1)
        precondition(t.retry(0, error: 60) == .error(60))
        UserSpace.put(time + 8, 1_000_000_000)
        precondition(t.run(0, 15, word, 7, 0, time) == .error(22))
        precondition(t.run(0, 15, word, 7, 24, .max) == .error(14))
        precondition(t.run(0, 2, 4095) == .error(14) && t.run(0, 3, 4000) == .error(14))
        precondition(t.run(0, 4, 4000) == .error(14) && t.run(0, 21, vector, .max) == .error(22))
        precondition(t.run(0, 21, 4090, 2) == .error(14) && t.run(0, 26, 0) == .error(45))
        print("FreeBSD umtx tests passed")
    }
}
