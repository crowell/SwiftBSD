import Synchronization

struct UserFrame {
    var x0: UInt64 = 8, x1: UInt64 = 3, x2: UInt64 = 0, x3: UInt64 = 32
    var x4: UInt64 = 0, x8: UInt64 = 202
}
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }

extension Span where Element == UInt8 {
    func littleWord(at index: Int) -> UInt64 {
        var n: UInt64 = 0
        for i in 0..<8 { n |= UInt64(self[index + i]) << (i * 8) }
        return n
    }
}
extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at index: Int) {
        for i in 0..<8 { self[index + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
}

// Bounded host-side guest memory, large enough for a full process table.
enum UserSpace {
    static let limit: UInt64 = 36 << 10
    private static let page = Mutex([UInt8](repeating: 0xaa, count: Int(limit)))
    static func read<T>(_ va: UInt64, _ n: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard va > 0, va < limit, n <= limit - va else { return nil }
        let copy = page.withLock { $0 }
        return body(copy.span.extracting(Int(va)..<Int(va + n)))
    }
    static func write(_ va: UInt64, _ n: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard va > 0, va < limit, n <= limit - va else { return false }
        page.withLock { memory in
            let range = Int(va)..<Int(va + n)
            var part = Array(memory[range])
            var span = part.mutableSpan
            body(&span)
            memory.replaceSubrange(range, with: part)
        }
        return true
    }
    static func word(_ va: UInt64) -> UInt64 { read(va, 8) { $0.littleWord(at: 0) }! }
    static func put(_ va: UInt64, _ n: UInt64) {
        precondition(write(va, 8) { $0.storeWord(n, at: 0) })
    }
}

@main
struct ProcessInfoTests {
    static func main() {
        let peers = PeerSlots<UInt8>(repeating: 0).count
        #if XFCE
        precondition(peers == 384)
        #else
        precondition(peers == 64)
        #endif
        precondition(ThreadWaitSlots<UInt8>(repeating: 0).count >= Int(ProcessCapacity.count) + peers)
        var info = ProcessInfo()
        var rows = ProcessInfo.Rows(repeating: nil)
        var peer: ProcessInfo.Thread?
        info.rename(Array("/sbin/init".utf8).span)
        rows[0] = info.record(pid: 1, ppid: 0, uid: 0, group: 0, session: 0, state: .sleeping)
        info.rename(Array("/bin/sh".utf8).span)
        rows[2] = info.record(pid: 2, ppid: 1, uid: 1000, group: 2, session: 2,
                              tty: (34, 2), state: .sleeping)
        info.rename(Array("/bin/ps".utf8).span)
        rows[16] = info.record(pid: 3, ppid: 2, uid: 1000, group: 3, session: 2,
                               tty: (34, 3), state: .running)
        rows[2]?.thread.sleepSeconds = 7
        rows[2]?.residentSeconds = 21
        rows[16]?.thread.pctCPU = 3150 // multiple runnable threads can exceed one CPU
        rows[16]?.thread.lastCPU = 2
        var request = UserFrame()
        var snapshots = 0
        func query(_ selector: UInt64 = 8, _ argument: UInt64? = nil) -> ResultCode? {
            request.x1 = argument == nil ? 3 : 4
            UserSpace.put(16, selector | (argument ?? 0) << 32)
            return ProcessInfo.call(request) { output, peers, includeThreads in
                snapshots += 1
                output = rows
                if includeThreads { peers[peers.count - 1] = peer }
            }
        }
        func name(_ row: UInt64) -> String {
            UserSpace.read(64 + row * 1088 + 447, 20) { bytes in
                var result: [UInt8] = []
                for i in 0..<20 {
                    if bytes[i] == 0 { break }
                    result.append(bytes[i])
                }
                return String(decoding: result, as: UTF8.self)
            }!
        }

        precondition(query() == nil && snapshots == 0) // unrelated MIB
        for selector: UInt64 in [0, 8, 24] {
            let named = UserFrame(x8: 570)
            let result = ProcessInfo.call(named, namedTable: selector) { output, _, includeThreads in
                precondition(includeThreads == (selector != 8))
                output = rows
            }
            precondition(result == .value(0) && UserSpace.word(32) == 3 * 1088)
        }
        UserSpace.put(8, 14 << 32 | 1)
        precondition(query() == .value(0) && UserSpace.word(32) == 3 * 1088)
        request.x2 = 64
        precondition(query() == .value(0))
        precondition(UserSpace.word(64 + 1088 + 316) == (21 << 32 | 7))
        precondition(UserSpace.word(64 + 2 * 1088 + 308) == 3150)
        precondition(UserSpace.word(64 + 2 * 1088 + 568) == (2 << 32 | 2))
        precondition(name(0) == "init" && name(1) == "sh" && name(2) == "ps")
        precondition(UserSpace.word(64) == 1088 && UserSpace.word(72) == 0)
        precondition(UserSpace.word(64 + 1088 + 72) == (1 << 32 | 2))
        precondition(UserSpace.word(64 + 2 * 1088 + 72) == (2 << 32 | 3))
        precondition(UserSpace.word(64 + 1088 + 168) == (1000 << 32 | 1000))
        precondition(UserSpace.word(64 + 560) == .max) // init has no controlling tty
        precondition(UserSpace.word(64 + 1088 + 80) == (3 << 32 | 2)) // foreground changed
        precondition(UserSpace.word(64 + 1088 + 88) == (2 << 32 | 2))
        precondition(UserSpace.word(64 + 1088 + 100) == 34)
        precondition(UserSpace.word(64 + 1088 + 368) == 0x10000002)
        precondition(UserSpace.word(64 + 1088 + 376) == 3)
        precondition(UserSpace.word(64 + 2 * 1088 + 376) == 1)
        precondition(UserSpace.word(64 + 2 * 1088 + 560) == 34)
        precondition(UserSpace.word(64 + 1088 + 388) & 255 == 3)
        precondition(UserSpace.word(64 + 2 * 1088 + 388) & 255 == 2)
        precondition(UserSpace.word(64 + 2 * 1088 + 596) == (100003 << 32 | 1))
        precondition(UserSpace.word(64 + 2 * 1088 + 394) == 0x7370) // ps
        precondition(UserSpace.word(64 + 3 * 1088) == 0xaaaa_aaaa_aaaa_aaaa)
        precondition(query(3, 2) == .value(0) && UserSpace.word(32) == 2176)
        precondition(query(4, 34) == .value(0) && UserSpace.word(32) == 2176)
        for selector: UInt64 in [5, 6, 10, 11, 5 | 16] {
            precondition(query(selector, 1000) == .value(0) && UserSpace.word(32) == 2176)
        }
        precondition(name(0) == "sh" && name(1) == "ps")
        precondition(query(2, 2) == .value(0) && UserSpace.word(32) == 1088)
        precondition(UserSpace.word(64 + 80) == (3 << 32 | 2)) // even when ps is filtered
        precondition(query(1, 2) == .value(0) && UserSpace.word(32) == 1088)
        precondition(name(0) == "sh")
        precondition(query(1, 4) == .error(3))
        precondition(query(1) == .error(22))
        precondition(query(7, 2) == .error(2))
        precondition(query(4) == .error(22))
        precondition(query(4, 35) == .value(0) && UserSpace.word(32) == 0)
        precondition(query(2, 9) == .value(0) && UserSpace.word(32) == 0)

        // Distinct effective, real and saved IDs, including a supplementary
        // group equal to the effective GID. FreeBSD preserves both entries.
        rows[16] = info.record(pid: 3, ppid: 2, uid: 101, group: 3, session: 2, state: .running,
                               nice: -7, loginClass: Array("daemon\0ignored".utf8).span,
                               realUID: 102, savedUID: 103, gid: 201, realGID: 202, savedGID: 203,
                               groups: [UInt32(201), 501, 502].span)
        UserSpace.put(32, 1088)
        for (key, value): (UInt64, UInt64) in [(5, 101), (6, 102), (10, 202), (11, 201), (27, 201)] {
            precondition(query(key, value) == .value(0) && UserSpace.word(32) == 1088)
            precondition(name(0) == "ps")
        }
        precondition(UserSpace.word(64 + 168) == (102 << 32 | 101))
        precondition(UserSpace.word(64 + 176) == (202 << 32 | 103))
        precondition(UserSpace.word(64 + 184) == (4 << 32 | 203))
        precondition(UserSpace.word(64 + 192) == (201 << 32 | 201))
        precondition(UserSpace.word(64 + 200) == (502 << 32 | 501))
        precondition(UserSpace.word(64 + 208) == 0 && UserSpace.word(64 + 588) == 0)
        precondition(UserSpace.word(64 + 389) & 255 == 249) // signed char -7
        precondition(UserSpace.word(64 + 484) == 0x0000_6e6f_6d65_6164) // daemon
        for (key, value): (UInt64, UInt64) in [(5, 102), (6, 101), (10, 201), (11, 202), (11, 501)] {
            precondition(query(key, value) == .value(0) && UserSpace.word(32) == 0)
        }

        // A full kinfo_proc holds the effective GID plus 15 others, and
        // truncates the login class independently to 17 bytes plus NUL.
        let ids = Array(UInt32(1)...64)
        for n in [15, 16, 64] {
            rows[16] = info.record(pid: 3, ppid: 2, uid: 1000, group: 3, session: 2, state: .running,
                                   nice: 20, loginClass: Array("abcdefghijklmnopqrst".utf8).span,
                                   groups: ids.span.extracting(0..<n))
            UserSpace.put(32, 1088)
            precondition(query(1, 3) == .value(0))
            precondition(UserSpace.word(64 + 184) == (16 << 32 | 1000))
            precondition(UserSpace.word(64 + 192) == (1 << 32 | 1000))
            precondition(UserSpace.word(64 + 248) == (15 << 32 | 14))
            precondition(UserSpace.word(64 + 256) == 0)
            precondition(UserSpace.word(64 + 389) & 255 == 20)
            precondition(UserSpace.word(64 + 500) == 113) // "q" followed by NUL
            precondition(UserSpace.word(64 + 588) == (n > 15 ? 0x8000_0000 : 0))
        }
        UserSpace.put(32, 489)
        UserSpace.put(64 + 489, .max)
        precondition(query(1, 3) == .error(12) && UserSpace.word(32) == 489)
        precondition(UserSpace.word(64 + 489) == .max)

        // A runnable sibling and an unreaped child in slots unrelated to PID.
        info.rename(Array("/bin/sleep".utf8).span)
        rows[7] = info.record(pid: 5, ppid: 2, uid: 1000, group: 5, session: 5,
                              tty: (34, 5), state: .runnable)
        rows[12] = info.record(pid: 17, ppid: 5, uid: 1000, group: 5, session: 5,
                               state: .zombie(0x2a00))
        rows[12]!.footprint = .init(resident: 4096, virtual: 8192)
        UserSpace.put(32, 2 * 1088)
        precondition(query(3, 5) == .value(0) && UserSpace.word(32) == 2 * 1088)
        precondition(UserSpace.word(64 + 80) == (5 << 32 | 5)) // different session
        precondition(UserSpace.word(64 + 388) & 255 == 2)
        precondition(UserSpace.word(64 + 568) == 0xffff_ffff) // runnable, off CPU
        precondition(UserSpace.word(64 + 1088 + 72) == (5 << 32 | 17))
        precondition(UserSpace.word(64 + 1088 + 256) == 0 && UserSpace.word(64 + 1088 + 264) == 0)
        precondition(UserSpace.word(64 + 1088 + 304) & 0xffff == 0x2a00)
        precondition(UserSpace.word(64 + 1088 + 388) & 255 == 5)
        rows[7]?.state = .stopped
        precondition(query(1, 5) == .value(0))
        precondition(UserSpace.word(64 + 388) & 255 == 4)
        UserSpace.put(32, 2 * 1088)
        rows[12]?.ppid = 1 // Reparented before init collects it.
        precondition(query(1, 17) == .value(0) && UserSpace.word(64 + 72) == (1 << 32 | 17))
        precondition(name(0) == "sleep")
        rows[12] = nil
        precondition(query(1, 17) == .error(3)) // reaped

        info.rename(Array("/bin/abcdefghijklmnopqrstuv".utf8).span)
        rows[16] = info.record(pid: 3, ppid: 2, uid: 1000, group: 3, session: 2, state: .running)
        UserSpace.put(32, 1088)
        precondition(query(1, 3) == .value(0) && name(0) == "abcdefghijklmnopqrs")
        UserSpace.put(32, 449)
        UserSpace.put(64 + 449, .max)
        precondition(query(0) == .error(12) && UserSpace.word(32) == 449)
        precondition(UserSpace.word(64 + 449) == .max)
        request.x2 = UserSpace.limit - 1
        precondition(query() == .error(14))
        request.x4 = 8
        precondition(query() == .error(1))
        request.x4 = 0
        request.x0 = .max
        precondition(query() == .error(14))

        request = UserFrame()
        let main = ProcessInfo.Thread(pid: 3, tid: 100003, name: nil, priority: 83, runnable: true)
        var threadName = ProcessInfo.Command(repeating: 0)
        for i in 0..<19 { threadName[i] = UInt8(65 + i) }
        peer = .init(pid: 3, tid: 100103, name: threadName, priority: 5, runnable: false)
        rows[16] = info.record(pid: 3, ppid: 2, uid: 1000, group: 3, session: 2, state: .running,
                               thread: main, threadCount: 2)
        rows[16]!.footprint = .init(text: 16384, data: 4096, stack: 32768, resident: 65536, virtual: 131072)
        rows[16]!.started = (123, 456)
        rows[16]!.thread.usage = .init(userUS: 1_900_001, systemUS: 500_000, maxRSS: 16,
                                       faults: 37, signals: 9, voluntary: 4, involuntary: 5)
        rows[16]!.children = .init(userUS: 3_750_000, systemUS: 750_000, faults: 23)
        peer!.usage = .init(userUS: 500, faults: 7, signals: 2)
        peer!.ioWait = .read
        precondition(query(1, 3) == .value(0) && UserSpace.word(32) == 1088)
        precondition(query(0) == .value(0) && UserSpace.word(32) == 5 * 1088)
        request.x2 = 64
        precondition(query(17, 3) == .value(0) && UserSpace.word(32) == 2176)
        precondition(UserSpace.word(64 + 596) == (100003 << 32 | 2))
        precondition(UserSpace.word(64 + 1088 + 596) == (100103 << 32 | 2))
        precondition(UserSpace.word(64 + 1088 + 604) & 0xffff_ffff == 0x3d3d3d03)
        peer!.priorityClass = 10
        precondition(query(17, 3) == .value(0))
        precondition(UserSpace.word(64 + 1088 + 604) & 0xffff_ffff == 0x0d0d0d0a)
        precondition(UserSpace.word(64 + 1088 + 388) & 255 == 3)
        precondition(UserSpace.word(64 + 1088 + 394) == 0x4847464544434241)
        precondition(UserSpace.word(64 + 411) == 0)
        precondition(UserSpace.word(64 + 1088 + 411) == 0x647265706970) // piperd
        peer!.ioWait = .write
        precondition(query(17, 3) == .value(0))
        precondition(UserSpace.word(64 + 1088 + 411) == 0x727765706970) // pipewr
        peer!.ioWait = .select(console: false)
        precondition(query(17, 3) == .value(0))
        precondition(UserSpace.word(64 + 1088 + 411) == 0x7463656c6573) // select
        precondition(peer!.ioWait?.watchesConsole == false)
        peer!.ioWait = .kevent(console: true)
        precondition(peer!.ioWait?.watchesConsole == true && query(17, 3) == .value(0))
        precondition(UserSpace.word(64 + 1088 + 411) == 0x64616572716b) // kqread
        peer!.ioWait = .console
        precondition(peer!.ioWait?.watchesConsole == true && query(17, 3) == .value(0))
        precondition(UserSpace.word(64 + 1088 + 411) == 0x6e69797474) // ttyin
        precondition(UserSpace.word(64 + 1088 + 502) & 0xffff_ffff == 0x535251)
        precondition(UserSpace.word(64 + 256) == 131072 && UserSpace.word(64 + 264) == 16)
        precondition(UserSpace.word(64 + 280) == 4 && UserSpace.word(64 + 288) == 1)
        precondition(UserSpace.word(64 + 296) == 8 && UserSpace.word(64 + 1088 + 264) == 16)
        precondition(UserSpace.word(64 + 328) == 2_400_001 && UserSpace.word(64 + 1088 + 328) == 500)
        precondition(UserSpace.word(64 + 336) == 123 && UserSpace.word(64 + 344) == 456)
        precondition(UserSpace.word(64 + 352) == 4 && UserSpace.word(64 + 360) == 500_000)
        precondition(UserSpace.word(64 + 608) == 1 && UserSpace.word(64 + 616) == 900_001)
        precondition(UserSpace.word(64 + 632) == 500_000 && UserSpace.word(64 + 640) == 16)
        precondition(UserSpace.word(64 + 672) == 37 && UserSpace.word(64 + 1088 + 672) == 7)
        precondition(UserSpace.word(64 + 728) == 9 && UserSpace.word(64 + 1088 + 728) == 2)
        precondition(UserSpace.word(64 + 736) == 4 && UserSpace.word(64 + 744) == 5)
        precondition(UserSpace.word(64 + 752) == 3 && UserSpace.word(64 + 776) == 750_000)
        precondition(UserSpace.word(64 + 816) == 0)
        UserSpace.put(32, 673)
        UserSpace.put(64 + 673, .max)
        precondition(query(1, 3) == .error(12) && UserSpace.word(64 + 673) == .max)
        peer = nil
        request.x2 = 0
        let count = UInt64(rows.count)
        for i in 0..<rows.count {
            rows[i] = info.record(pid: UInt64(i + 1), ppid: UInt64(i), uid: 0, group: 0, session: 0,
                                  state: i == rows.count - 1 ? .running : .sleeping)
        }
        precondition(query() == .value(0) && UserSpace.word(32) == count * 1088)
        request.x2 = 64
        precondition(query() == .value(0) && UserSpace.word(32) == count * 1088)
        precondition(UserSpace.word(64 + (count - 1) * 1088 + 72) == ((count - 1) << 32 | count))
        precondition(UserSpace.word(64 + count * 1088) == 0xaaaa_aaaa_aaaa_aaaa)
        print("Process sysctl tests passed")
    }
}
