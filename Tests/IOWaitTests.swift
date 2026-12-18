import Synchronization

struct UserFrame {
    var x0: UInt64 = 0, x1: UInt64 = 0, x2: UInt64 = 0, x3: UInt64 = 0
    var x4: UInt64 = 0, x5: UInt64 = 0, x8: UInt64 = 0
}
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }

extension Span where Element == UInt8 {
    func littleWord(at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[offset + i]) << (i * 8) }
        return value
    }
}
extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
}

enum UserSpace {
    private static let memory = Mutex([UInt8](repeating: 0, count: 4096))
    static func accessible(_ va: UInt64, _ count: UInt64, writing: Bool = false) -> Bool {
        let end: UInt64 = writing ? 3584 : 4096
        return va > 0 && va < end && count <= end - va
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
            var bytes = Array(page[range])
            var span = bytes.mutableSpan
            body(&span)
            page.replaceSubrange(range, with: bytes)
        }
        return true
    }
    static func put(_ va: UInt64, _ value: UInt64) {
        precondition(write(va, 8) { $0.storeWord(value, at: 0) })
    }
    static func word(_ va: UInt64) -> UInt64 { read(va, 8) { $0.littleWord(at: 0) }! }
}

struct Filesystem {
    var ready = [UInt16](repeating: 0, count: 19)
    var interrupted: Int?
    func eventDenied(_ fd: Int) -> Bool { false }
    var pollResult = ResultCode.value(0)

    mutating func readiness(_ fd: Int, _ events: UInt16) -> UInt16? {
        guard ready.indices.contains(fd) else { return 0x20 } // POLLNVAL
        if interrupted == fd { return nil }
        return ready[fd] & (events | 0x38) // POLLERR, POLLHUP and POLLNVAL are unconditional
    }

    mutating func poll(_ r: UserFrame) -> ResultCode {
        let count = r.x1 & 0xffff_ffff
        guard count <= 1024 else { return .error(22) }
        if count == 0 { return .value(0) }
        guard UserSpace.accessible(r.x0, count * 8, writing: true) else { return .error(14) }
        return pollResult
    }
}

@main
struct IOWaitTests {
    static func main() {
        let read: UInt64 = 256, write: UInt64 = 512, except: UInt64 = 768, time: UInt64 = 1024
        let put = UserSpace.put, word = UserSpace.word
        var fs = Filesystem()
        var deadline: UInt64?
        func scan(_ r: UserFrame, now: UInt64 = 100, hz: UInt64 = 1_000_000) -> ResultCode? {
            let result = IOWait.scan(r, fs: &fs, deadline: &deadline, now: now, hz: hz)
            if result != nil { deadline = nil } // scheduler retains only blocked calls
            return result
        }
        func timeout(_ seconds: UInt64, _ fraction: UInt64) {
            deadline = nil
            put(time, seconds)
            put(time + 8, fraction)
        }

        // LP64 fd_set words are 64 bits. Count ready bits across all sets,
        // including one descriptor being ready for both reading and writing.
        let all = UserFrame(x0: 19, x1: read, x2: write, x3: except, x4: time, x8: 93)
        timeout(0, 0)
        fs.ready[0] = 0x45
        fs.ready[2] = 4
        fs.ready[3] = 0x82
        fs.ready[18] = 0x41
        put(read, 0x40005)
        put(write, 0x40005)
        put(except, 12)
        put(read + 8, .max)
        precondition(scan(all) == .value(5))
        precondition(word(read) == 0x40001 && word(write) == 5 && word(except) == 8)
        precondition(word(read + 8) == .max) // only one word was requested
        put(read + 8, 0)
        fs.ready[2] = 0x10 // HUP sets read and write
        fs.ready[3] = 0x08 // ERR sets all requested bits
        put(read, 12)
        put(write, 12)
        put(except, 12)
        precondition(scan(all) == .value(5))
        precondition(word(read) == 12 && word(write) == 12 && word(except) == 8)

        fs = Filesystem()
        let select = UserFrame(x0: 19, x1: read, x4: time, x8: 93)
        timeout(2, 3) // timeval in microseconds
        put(read, 5)
        precondition(scan(select) == nil && deadline == 2_000_103 && word(read) == 5)
        precondition(scan(select, now: 2000) == nil && deadline == 2_000_103 && word(read) == 5)
        fs.ready[2] = 0x41
        precondition(scan(select, now: 3000) == .value(1) && word(read) == 4)
        fs.ready[2] = 0
        let pselect = UserFrame(x0: 19, x1: read, x4: time, x8: 522)
        timeout(1, 1001) // timespec in nanoseconds, rounded up to a whole tick
        precondition(scan(pselect) == nil && deadline == 1_000_102)
        precondition(scan(pselect, now: 1_000_101) == nil && word(read) == 4)
        precondition(scan(pselect, now: 1_000_102) == .value(0) && word(read) == 0)

        timeout(0, 0)
        put(read, 1 << 19) // outside nfds
        precondition(scan(select) == .value(0) && word(read) == 0)
        put(read, 1 << 19)
        precondition(scan(UserFrame(x0: 20, x1: read, x4: time, x8: 93)) == .error(9))
        put(read, 0)
        let wide = UserFrame(x0: 1024, x1: read, x4: time, x8: 93)
        put(read + 120, 1 << 63) // fd 1023
        precondition(scan(wide) == .error(9))
        put(read + 120, 0)
        precondition(scan(wide) == .value(0))
        // A fully populated word is valid. A retry must preserve every
        // input bit, even the ignored ones above nfds in the last word.
        fs.ready = [UInt16](repeating: 0, count: 256)
        let many = UserFrame(x0: 193, x1: read, x2: write, x4: time, x8: 522)
        timeout(2, 0)
        put(read, .max)
        put(read + 8, 1)
        put(read + 16, 4)
        put(read + 24, .max)
        put(write, 0)
        put(write + 16, 4)
        precondition(scan(many) == nil && word(read) == .max && word(read + 24) == .max)
        fs.ready[63] = 0x41
        fs.ready[130] = 0x45
        fs.ready[192] = 0x41
        fs.ready[193] = 0x41
        precondition(scan(many) == .value(4))
        precondition(word(read) == 1 << 63 && word(read + 8) == 0)
        precondition(word(read + 16) == 4 && word(read + 24) == 1 && word(write + 16) == 4)
        timeout(0, 0)
        precondition(scan(wide) == .value(3))
        put(read + 32, 1)
        precondition(scan(wide) == .error(9) && word(read + 32) == 1)
        fs = Filesystem()
        for n: UInt64 in [1025, .max] {
            precondition(scan(UserFrame(x0: n, x4: time, x8: 93)) == .error(22))
        }
        put(read, 4)
        fs.ready[2] = 0x20
        precondition(scan(select) == .error(9))
        fs.interrupted = 2
        precondition(scan(select) == .error(4) && word(read) == 4)
        fs = Filesystem()
        for address: UInt64 in [.max, 4092, 3584] {
            precondition(scan(UserFrame(x0: 1, x1: address, x4: time, x8: 93)) == .error(14))
        }
        precondition(scan(UserFrame(x4: 4088, x8: 522)) == .error(14))
        precondition(scan(UserFrame(x4: time, x8: 93)) == .value(0))
        precondition(scan(UserFrame(x8: 522)) == nil && deadline == nil)

        let ppoll = UserFrame(x0: 128, x1: 1, x2: time, x8: 545)
        timeout(0, 0)
        precondition(scan(ppoll) == .value(0))
        timeout(0, 1)
        precondition(scan(ppoll) == nil && deadline == 101)
        precondition(scan(ppoll, now: 101) == .value(0))
        var poll = UserFrame(x0: 128, x1: 1, x2: 7, x8: 209)
        precondition(scan(poll) == nil && deadline == 7100) // milliseconds
        precondition(scan(poll, now: 7099) == nil && deadline == 7100)
        precondition(scan(poll, now: 7100) == .value(0))
        poll.x2 = 0
        precondition(scan(poll) == .value(0))
        poll.x2 = 0xffff_ffff // signed int -1, infinite
        precondition(scan(poll) == nil && deadline == nil)
        fs.pollResult = .value(1)
        precondition(scan(poll) == .value(1))
        fs.pollResult = .error(4)
        precondition(scan(ppoll) == .error(4))
        fs.pollResult = .value(0)
        precondition(scan(UserFrame(x0: .max, x1: 1, x8: 209)) == .error(14))
        precondition(scan(UserFrame(x2: .max, x8: 545)) == .error(14))
        for r in [select, pselect, ppoll] {
            timeout(.max, 0)
            precondition(scan(r) == .error(22))
            timeout(0, .max)
            precondition(scan(r) == .error(22))
            timeout(0, r.x8 == 93 ? 1_000_000 : 1_000_000_000)
            precondition(scan(r) == .error(22))
            timeout(UInt64(Int64.max), 0)
            precondition(scan(r) == .error(22))
            timeout(1, 0)
            precondition(scan(r, now: .max - 1) == .error(22))
        }
        print("FreeBSD I/O wait tests passed")
    }
}
