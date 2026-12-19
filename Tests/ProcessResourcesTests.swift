import Synchronization

struct UserFrame {
    let x0, x1, x2, x8: UInt64
    var x3: UInt64 = 0, x4: UInt64 = 0, x5: UInt64 = 0
}
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }
extension Span where Element == UInt8 {
    func littleWord(at index: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 { value |= UInt64(self[index + i]) << (i * 8) }
        return value
    }
}
extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at index: Int) {
        for i in 0..<8 { self[index + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
}
enum UserSpace {
    private static let memory = Mutex([UInt8](repeating: 0xaa, count: 256))
    static func read<T>(_ address: UInt64, _ n: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard address > 0, address < 256, n <= 256 - address else { return nil }
        let page = memory.withLock { $0 }
        return body(page.span.extracting(Int(address)..<Int(address + n)))
    }
    static func write(_ address: UInt64, _ n: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard address > 0, address < 256, n <= 256 - address else { return false }
        memory.withLock { page in
            let range = Int(address)..<Int(address + n)
            var part = Array(page[range])
            var span = part.mutableSpan
            body(&span)
            page.replaceSubrange(range, with: part)
        }
        return true
    }
    static func limits(_ soft: UInt64, _ hard: UInt64) {
        precondition(write(16, 16) {
            $0.storeWord(soft, at: 0)
            $0.storeWord(hard, at: 8)
        })
    }
    static func word(_ address: UInt64) -> UInt64 { read(address, 8) { $0.littleWord(at: 0) }! }
    static func name(_ value: String) {
        let bytes = Array(value.utf8) + [0]
        memory.withLock { $0.replaceSubrange(64..<(64 + bytes.count), with: bytes) }
    }
}

@main
struct ProcessResourcesTests {
    private static func scheduling() {
        var resources = ProcessResources()
        func call(_ number: UInt64, _ first: UInt64 = 0, _ second: UInt64 = 0,
                  _ third: UInt64 = 0, uid: UInt64 = 0) -> ResultCode? {
            resources.call(UserFrame(x0: first, x1: second, x2: third, x8: number),
                           pid: 2, uid: uid)
        }
        let address: UInt64 = 201 // deliberately unaligned struct sched_param
        func request(_ value: UInt64) {
            precondition(UserSpace.write(address, 8) { $0.storeWord(value, at: 0) })
        }
        precondition(call(581) == nil) // sched_getcpu is dispatched by Scheduler
        precondition(call(331) == nil) // yield handled by the scheduler
        precondition(call(330, 0) == .value(2))
        precondition(call(330, 0xffff_ffff_0000_0002) == .value(2))
        precondition(call(330, 1) == .error(45)) // another process
        precondition(call(328, .max, .max) == .error(3))
        for policy in 1...UInt64(3) {
            precondition(call(332, policy) == .value(policy == 2 ? 167 : 31))
            precondition(call(333, policy) == .value(0))
        }
        precondition(call(332, 4) == .error(22))
        precondition(call(333, .max) == .error(22))
        precondition(call(327, .max, .max) == .error(14)) // copyin first
        precondition(call(329, 0, 2, 253, uid: 1000) == .error(14))
        precondition(call(328, 2, 253) == .error(14))
        request(.max)
        precondition(call(328, 2, address) == .value(0))
        precondition(UserSpace.word(address) == 0xffff_ffff_0000_0054)
        precondition(call(327, 0, address, uid: 1000) == .value(0))
        precondition(resources.sliceBudget == 32)
        request(0)
        precondition(call(327, 2, address, uid: 1000) == .value(0))
        precondition(resources.sliceBudget == 16)
        let child = resources
        request(167)
        precondition(call(329, 0, 2, address, uid: 1000) == .error(1))
        precondition(call(329, 0, 2, address) == .value(0))
        precondition(resources.sliceBudget > 32 && resources.nice == 0 && child.sliceBudget == 16)
        for value in [UInt64(168), 256, 65536, 1 << 24, .max] {
            request(value)
            precondition(call(327, 0, address) == .error(22))
        }
        request(32)
        precondition(call(329, 0, 3, address) == .error(22))
        request(31)
        precondition(call(329, 0, 0, address) == .error(22))
        precondition(call(329, 0, 1, address) == .error(45))
        precondition(call(329, 0, 3, address) == .error(45))
        precondition(call(328, 0, address) == .value(0) && UserSpace.word(address) == 167)
        precondition(call(334, 0, address) == .error(45)) // no timer online
        resources.timerOnline = true
        for policy in [UInt64(1), 3] {
            request(31)
            precondition(call(329, 0, policy, address) == .value(0))
            precondition(call(330, 0) == .value(policy))
            precondition(resources.scheduling.kind.rawValue == (policy == 1 ? 10 : 2))
            precondition(resources.scheduling.value == 0 && resources.scheduling.rank == 8)
            request(32)
            precondition(call(327, 0, address) == .error(22))
            precondition(call(328, 0, address) == .value(0) && UserSpace.word(address) == 31)
            request(0)
            precondition(call(327, 0, address) == .value(0))
            precondition(call(330, 0) == .value(policy))
            precondition(resources.scheduling.value == 31 && resources.scheduling.rank == 39)
        }
        precondition(call(329, 0, 2, address) == .value(0))
        precondition(resources.scheduling.kind == .normal && resources.scheduling.rank == 223)
        precondition(call(334, .max, address) == .error(3))
        precondition(call(334, 2, 241) == .error(14))
        precondition(call(334, 0, 240) == .value(0))
        precondition(UserSpace.word(240) == 0 && UserSpace.word(248) == 10_000_000)
    }

    private static func profiling() {
        var resources = ProcessResources()
        func request(_ scale: UInt64, at address: UInt64 = 40, size: UInt64 = 8) -> ResultCode? {
            resources.call(.init(x0: address, x1: size, x2: 100, x8: 44, x3: scale), pid: 1, uid: 10)
        }
        precondition(request(1) == .error(45))
        precondition(request(0) == .value(0))
        resources.timerOnline = true
        precondition(UserSpace.write(40, 8) { $0.storeWord(0xffff, at: 0) })
        precondition(request(32768) == .value(0))
        precondition(request(65537) == .error(22)) // existing profile retained
        for pc: UInt64 in [99, 103, 104, 107, 115, 116, .max] { resources.sample(pc) }
        precondition(UserSpace.word(40) == 0x0001_0000_0002_0000)
        var child = resources
        resources.stopProfiling()
        resources.sample(100)
        precondition(UserSpace.word(40) & 0xffff == 0)
        child.sample(100)
        precondition(UserSpace.word(40) & 0xffff == 1)
        precondition(request(65536, size: 3) == .value(0))
        resources.sample(102) // do not straddle the end of the supplied buffer
        precondition(UserSpace.word(40) == 0x0001_0000_0002_0001)
        precondition(request(65536, at: 252) == .value(0))
        resources.sample(104) // copyout fault disables further samples
        resources.sample(100)
        precondition(UserSpace.word(248) == 0xaaaa_aaaa_aaaa_aaaa)
        precondition(request(65536, at: .max) == .value(0))
        resources.sample(106) // address addition would overflow
        precondition(request(0) == .value(0))
    }

    static func main() {
        profiling()
        scheduling()
        var resources = ProcessResources()
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  uid: UInt64 = 0) -> ResultCode? {
            resources.call(UserFrame(x0: a, x1: b, x2: c, x8: n), pid: 2, uid: uid,
                           resizeStack: { _, _ in true })
        }
        let word = UserSpace.word
        var affinity = UserFrame(x0: 3, x1: 1, x2: .max, x8: 487, x3: 128, x4: 64)
        precondition(ProcessResources.copyAffinity(affinity, policy: 2) == .value(0))
        precondition(word(64) == 1 && word(184) == 0 && word(192) == 0xaaaa_aaaa_aaaa_aaaa)
        affinity.x3 = 0
        precondition(ProcessResources.copyAffinity(affinity, policy: 2) == .error(34))
        affinity.x3 = .max
        precondition(ProcessResources.copyAffinity(affinity, policy: 2) == .error(14))
        var domain = UserFrame(x0: 3, x1: 2, x2: 2, x8: 561, x3: 32, x4: 64, x5: 96)
        precondition(ProcessResources.copyAffinity(domain, policy: 2) == .value(0))
        precondition(word(64) == 1 && word(88) == 0 && word(96) == 2)
        domain.x5 = 255
        precondition(ProcessResources.copyAffinity(domain, policy: 2) == .error(14))
        for size in [UInt64(7), 33] {
            domain.x3 = size
            precondition(ProcessResources.copyAffinity(domain, policy: 2) == .error(34))
        }
        precondition(call(20, 0) == nil)
        precondition(call(89, 0) == .value(19))
        precondition(call(100, 0, 0) == .value(0) && resources.sliceBudget == 32)
        precondition(call(96, 0, 2, 100, uid: 1000) == .value(0))
        precondition(resources.nice == 20 && resources.sliceBudget == 12)
        precondition(call(96, 0, 0, 19, uid: 1000) == .error(13))
        precondition(call(100, 0, 2) == .value(20))
        precondition(call(96, 0, 0, 0xffff_ffe0) == .value(0))
        precondition(call(100, 0, 0) == .value(UInt64(bitPattern: -20)))
        precondition(resources.sliceBudget == 52)
        precondition(call(100, 0, 18) == .error(3))
        precondition(call(96, 1, 0) == .error(45))
        precondition(call(100, 2, 0) == .error(45))
        precondition(call(100, 3, 0) == .error(22))

        precondition(call(523, 128, 7) == .error(34))
        precondition(call(523, 128, 8) == .value(0))
        precondition(word(128) == 0x0074_6c75_6166_6564) // default
        precondition(call(523, 0, 8) == .error(14))
        UserSpace.name("daemon")
        precondition(call(524, 64, uid: 1000) == .error(1))
        precondition(call(524, 64) == .value(0))
        precondition(call(523, 128, 7) == .value(0))
        precondition(word(128) == 0x0000_6e6f_6d65_6164)
        UserSpace.name("")
        precondition(call(524, 64) == .error(22))
        UserSpace.name(String(repeating: "a", count: 33))
        precondition(call(524, 64) == .error(63))
        precondition(call(524, .max) == .error(14))
        precondition(resources.loginClass[0] == 100) // old name retained
        UserSpace.name(String(repeating: "b", count: 32))
        precondition(call(524, 64) == .value(0))
        precondition(call(523, 223, 33) == .value(0) && resources.loginClass[32] == 0)

        let infinity = UInt64(Int64.max)
        let ceilings: [UInt64] = [infinity, infinity, 32 << 20, 8 << 20, 0, 128 << 20, 128 << 20,
                                  17, 19, 0, 128 << 20, 8, 0, 32, 0, 8 * 16384]
        for (index, ceiling) in ceilings.enumerated() {
            let key = UInt64(index)
            // /etc/login.conf daemon requests unlimited except memorylocked.
            let requested = key == 6 ? 128 << 20 : infinity
            UserSpace.limits(requested, requested)
            precondition(call(195, key, 16) == .value(0))
            precondition(call(194, key, 16) == .value(0))
            precondition(word(16) == ceiling && word(24) == ceiling)
        }
        precondition(call(194, 16, 16) == .error(22))
        precondition(call(195, 17, 16) == .error(22))
        precondition(call(194, 0, 241) == .error(14))
        precondition(call(195, 8, .max) == .error(14))
        UserSpace.limits(1024, 2048)
        let change = UserFrame(x0: 3, x1: 16, x2: 0, x8: 195)
        precondition(resources.call(change, pid: 2, uid: 1000, resizeStack: { _, _ in false }) == .error(12))
        precondition(call(194, 3, 16) == .value(0) && word(16) == 8 << 20)
        UserSpace.limits(1024, 2048)
        precondition(call(195, 3, 16, uid: 1000) == .value(0))
        precondition(call(194, 3, 16) == .value(0) && word(16) == 1024 && word(24) == 2048)
        UserSpace.limits(4096, 4096)
        precondition(call(195, 3, 16, uid: 1000) == .error(1))
        UserSpace.limits(2, 5)
        precondition(call(195, 1, 16, uid: 1000) == .value(0))
        let inherited = resources
        UserSpace.limits(3, 6)
        precondition(call(195, 1, 16, uid: 1000) == .error(1))
        precondition(call(194, 1, 16) == .value(0) && word(16) == 2 && word(24) == 5)
        UserSpace.limits(.max, .max)
        precondition(call(195, 1, 16) == .value(0) && resources.fileSizeLimit == infinity)
        precondition(inherited.fileSizeLimit == 2)
        UserSpace.limits(4096, 8192)
        precondition(call(195, 6, 16, uid: 1000) == .value(0) && resources.lockLimit == 4096)
        let forked = resources
        UserSpace.limits(16384, 16384)
        precondition(call(195, 6, 16, uid: 1000) == .error(1))
        precondition(call(195, 6, 16) == .value(0) && resources.lockLimit == 16384)
        precondition(forked.lockLimit == 4096)
        UserSpace.limits(4, 9)
        precondition(call(195, 8, 16, uid: 1000) == .value(0))
        precondition(resources.descriptorLimit == 4 && call(89, 0) == .value(4))
        UserSpace.limits(6, 10)
        precondition(call(195, 8, 16, uid: 1000) == .error(1))
        precondition(call(194, 8, 16) == .value(0) && word(16) == 4 && word(24) == 9)
        UserSpace.limits(8, 7)
        precondition(call(195, 8, 16, uid: 1000) == .value(0) && resources.descriptorLimit == 7)
        UserSpace.limits(0, 0)
        precondition(call(195, 7, 16) == .value(0) && resources.processLimit == 1)
        let child = resources
        UserSpace.limits(.max, .max)
        precondition(call(195, 7, 16) == .value(0) && resources.processLimit == 17)
        precondition(call(195, 8, 16) == .value(0) && resources.descriptorLimit == 19)
        precondition(child.processLimit == 1 && child.descriptorLimit == 7)
        print("FreeBSD process resource tests passed")
    }
}
