import Foundation

// Host substitutes for the syscall frame, embedded payload and checked user
// memory helpers. Test against the actual packed FreeBSD image.
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }
struct UserFrame {
    var x6: UInt64 = 0, x15: UInt64 = 0
    var x0, x1, x2, x3, x4, x5, x8: UInt64
}
enum Platform {
    static var base = Data()
    static func withBase<T>(_ body: (Span<UInt8>) -> T) -> T { body(base.span) }
    static var world: [UInt8] = []
    static var machine: UInt16 = 0
    static func withWorld<T>(_ body: (Span<UInt8>) -> T) -> T {
        body(world.span)
    }

    static func withRescue<T>(_ body: (Span<UInt8>) -> T) -> T {
        body([127, 69, 76, 70].span)
    }
}
func clock_ticks() -> UInt64 { 0 }
#if !LOCAL_SOCKETS
enum SystemInfo {
    static let frequency: UInt64 = 1_000_000
    static let bootEpoch: UInt64? = 1_700_000_000
    static var monotonicTicks: UInt64 = 123456
}
#endif
extension SystemInfo {
    static var realtime: (seconds: UInt64, nanos: UInt64)? {
        guard let bootEpoch else { return nil }
        return (bootEpoch + monotonicTicks / frequency, monotonicTicks % frequency * 1_000_000_000 / frequency)
    }
    static func realtimeDeadline(_ seconds: UInt64, _ nanos: UInt64) -> UInt64? {
        guard let now = FileTime.now else { return nil }
        return FileTime(seconds: seconds, nanos: nanos).since(now).ticks(frequency)
    }
}
func cpu_random() -> UInt64 { UserSpace.randomWord }
func uart_ready() -> UInt8 { UserSpace.input.isEmpty ? 0 : 1 }
func uart_read() -> UInt8 { UserSpace.input.removeFirst() }
func uart_write(_ byte: UInt8) { UserSpace.output.append(byte) }

enum UserSpace {
    // Host equivalent of the VM backing. The ABI guest tests exercise
    // real page mappings, copy-on-write, fork and exec.
    struct SharedPages {
        private var storage: [UInt8] = []
        private var indices: [Int] = []
        private static var next = 0
        var count: Int { indices.count }
        func frame(_ n: Int) -> Int { indices[n] }
        mutating func resize(_ size: Int) -> Bool {
            if size > count {
                let n = size - count
                guard n <= 2048, Self.next + n <= 65536 else { return false }
                indices.append(contentsOf: Self.next..<(Self.next + n))
                Self.next += n
                storage.append(contentsOf: repeatElement(0, count: n * 4096))
            } else {
                storage.removeLast((count - size) * 4096)
                indices.removeLast(count - size)
            }
            return true
        }
        mutating func destroy() { _ = resize(0) }
        mutating func clearTail(from offset: Int) {
            for i in offset..<((offset + 4095) & ~4095) { storage[i] = 0 }
        }
        mutating func transfer(at offset: Int, address: UInt64, count: Int, writing: Bool) -> Bool {
            if writing {
                return UserSpace.read(address, UInt64(count)) { input in
                    for i in 0..<count { storage[offset + i] = input[i] }
                    return true
                } == true
            }
            return UserSpace.write(address, UInt64(count)) { output in
                for i in 0..<count { output[i] = storage[offset + i] }
            }
        }
    }

    static var randomWord: UInt64 = 0x8877_6655_4433_2211
    static var input: [UInt8] = []
    static var output: [UInt8] = []
    static func read<T>(_ address: UInt64, _ length: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard address > 0, address < memory.count, length <= memory.count - Int(address) else { return nil }
        return body(memory.span.extracting(Int(address)..<Int(address + length)))
    }
    static var memory = [UInt8](repeating: 0xee, count: 8192)
    static func lock(_ address: UInt64, _ count: UInt64, limit: UInt64) -> ResultCode {
        guard address == 4096, count <= 4096, limit >= 4096 else { return .error(12) }
        return .value(0)
    }
    static func string<T>(_ address: UInt64, limit: UInt64 = 4096, tooLong: T? = nil,
                          _ body: (Span<UInt8>) -> T) -> T? {
        guard address > 0, address < memory.count,
              let nul = memory[Int(address)...].firstIndex(of: 0) else { return nil }
        guard nul - Int(address) < limit else { return tooLong }
        return body(memory.span.extracting(Int(address)..<nul))
    }
    static func write(_ address: UInt64, _ length: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard address > 0, address < memory.count, length <= memory.count - Int(address) else { return false }
        let range = Int(address)..<Int(address + length)
        var buffer = Array(memory[range])
        var span = buffer.mutableSpan
        body(&span)
        memory.replaceSubrange(range, with: buffer)
        return true
    }
    static func text(_ offset: Int) -> String {
        String(decoding: memory[offset...].prefix { $0 != 0 }, as: UTF8.self)
    }
    static func word(_ offset: Int, _ length: Int = 8) -> UInt64 {
        memory[offset..<(offset + length)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }
}
extension Span where Element == UInt8 {
    func equals(_ text: String) -> Bool {
        let utf8 = text.utf8Span.span
        guard count == utf8.count else { return false }
        for i in 0..<count where self[i] != utf8[i] { return false }
        return true
    }
}
#if !STORAGE && !LOCAL_SOCKETS
@main
struct FSTests {
    static func expectExecError(_ fs: Filesystem, _ path: UInt64, _ expected: UInt64, uid: UInt64 = 0) {
        let result = fs.executableResult(path, uid: uid) { _ -> Bool in
            preconditionFailure("Image loader invoked for a rejected executable")
        }
        guard case .error(let actual) = result else { preconditionFailure("Expected exec error") }
        precondition(actual == expected)
    }

    // init and getty revoke either name of the shared serial device.
    // This is an in-memory fixture, never the host's actual console.
    private static func revokeConsole() {
        var fs = Filesystem()
        fs.newSession(11)
        func path(_ name: String) -> UInt64 {
            let data = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...data.count, with: data)
            return 1
        }
        func frame(_ number: UInt64, _ fd: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> UserFrame {
            UserFrame(x0: fd, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: number)
        }
        precondition(fs.call(frame(54, 0, 0x2000_7461)) == .value(0))
        precondition(fs.controllingTTY?.foreground == 11)
        precondition(fs.call(frame(5, path("/dev/ttyu0"), 2)) == .value(3))
        precondition(fs.call(frame(41, 3)) == .value(4))
        var peer = fs
        peer.onFork()
        precondition(peer.call(frame(56, path("/etc/motd"))) == .error(22))
        precondition(peer.call(frame(56, path("/dev/console")), uid: 7) == .error(1))
        precondition(fs.call(frame(4, 1, 1, 1)) == nil)
        precondition(peer.call(frame(56, path("/dev/console"))) == .value(0))
        precondition(fs.controllingTTY == nil && peer.controllingTTY == nil)
        precondition(fs.call(frame(5, path("/dev/tty"), 2)) == .error(6))
        precondition(fs.call(frame(3, 0, 3000, 1)) == .value(0))
        precondition(fs.call(frame(4, 1, 1, 1)) == .error(6))
        precondition(fs.call(frame(54, 3, 0x402c7413, 3000)) == .error(25))
        precondition(peer.call(frame(551, 4, 3000)) == .error(9))
        precondition(peer.readiness(4, 5) == 0x11)
        precondition(fs.call(frame(5, path("/dev/console"), 2)) == .value(5))
        precondition(fs.call(frame(54, 5, 0x2000_7461)) == .value(0))
        precondition(fs.controllingTTY?.foreground == 11)
        peer.onExit()
        precondition(fs.call(frame(4, 5, 1, 1)) == nil)
        precondition(fs.call(frame(56, path("/dev/ttyu0"))) == .value(0))
        precondition(fs.call(frame(4, 5, 1, 1)) == .error(6))
        fs.onExit()
    }

    // Match the libkvm live-kernel probe. No lookup or transfer ever
    // leaves this in-memory fake userspace and synthetic device tree.
    private static func liveKernelDevices() {
        var fs = Filesystem()
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  uid: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: n), uid: uid)
        }
        var previous: UInt64 = 0
        for path in ["/dev/mem", "/dev/kmem"] {
            let bytes = Array(path.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            precondition(call(5, 1, uid: 1000) == .error(13))
            precondition(call(5, 1, 1) == .error(13))
            precondition(call(5, 1, 2) == .error(13))
            precondition(call(5, 1, 0x400) == .error(13))
            precondition(call(5, 1, 0x100000) == .value(3)) // O_RDONLY | O_CLOEXEC
            precondition(!fs.canJoinJail)
            precondition(call(551, 3, 4000) == .value(0))
            let inode = UserSpace.word(4008, 8)
            precondition(inode != previous && UserSpace.word(4024, 2) == 0o020400)
            previous = inode
            for n: UInt64 in [3, 4, 120, 121, 289, 290, 475, 476, 478, 480] {
                precondition(call(n, 3, 8000, 1) == .error(6))
            }
            precondition(call(54, 3, 0x4004_667a, 8000) == .error(25))
            precondition(fs.withContents(3) { _ in true } == nil)
            precondition(fs.sharedMemory(3) == nil)
            precondition(call(6, 3) == .value(0))
        }
        let jail = Filesystem.JailRoot()
        jail.attach(&fs)
        precondition(call(5, 1) == .error(13))
        fs.onExit()
    }

    private static func sharedMemory() {
        var fs = Filesystem()
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: n))
        }
        UserSpace.memory.replaceSubrange(40..<44, with: [47, 97, 98, 0])
        UserSpace.memory.replaceSubrange(50..<54, with: [47, 99, 100, 0])
        precondition(call(571, 40, 0xa02, 0o600) == .value(3))
        precondition(call(480, 3, 4097) == .value(0))
        precondition(call(476, 3, 40, 4, 4095) == .value(2))
        precondition(call(572, 40, 50, 1) == .value(0))
        precondition(call(571, 40) == .error(2))
        precondition(call(482, 50) == .value(4))
        precondition(call(92, 4, 1) == .value(1))
        precondition(call(483, 50) == .value(0))
        precondition(call(6, 3) == .value(0))
        precondition(call(475, 4, 100, 2, 4095) == .value(2))
        precondition(UserSpace.memory[100] == 47 && UserSpace.memory[101] == 97)
        fs.onExec()
        precondition(call(475, 4, 100, 2) == .error(9))
        for _ in 0..<32 {
            precondition(call(571, 1, 2, 0o600, 3) == .value(3))
            precondition(call(476, 3, 40, 2) == .value(2))
            precondition(call(92, 3, 19, 8) == .value(0))
            precondition(call(92, 3, 20) == .value(8))
            precondition(call(6, 3) == .value(0))
        }
        fs.onExit()
    }

    // A worker round may outlive the fd that selected it. Hold the open
    // description, then prove that dup/fork retain identity while close,
    // reuse and a narrowed per-fd right invalidate the old fd snapshot.
    private static func workerDescriptionLifetime() {
        var fs = Filesystem()
        func frame(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> UserFrame {
            .init(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: number)
        }
        let path = Array("/tmp/worker-description".utf8) + [0]
        UserSpace.memory.replaceSubrange(1..<(1 + path.count), with: path)
        precondition(fs.call(frame(5, 1, 0x202, 0o600)) == .value(3))
        fs.fileGroup = 1
        precondition(fs.withWorkerDescription(3) { _, _ in true } == nil)
        fs.fileGroup = 0
        var oldIdentity: UInt64 = 0
        var oldSlot = -1
        precondition(fs.withWorkerDescription(3) { owner, held in
            oldIdentity = held.identity
            oldSlot = held.slot
            precondition(oldIdentity != 0 && held.canWrite && held.canPwrite)
            precondition(owner.workerDescriptionMatches(held, positionedWrite: false))
            precondition(owner.workerDescriptionMatches(held, positionedWrite: true))
            owner.fileGroup = 1
            precondition(!owner.workerDescriptionMatches(held, positionedWrite: false))
            owner.fileGroup = 0
            precondition(owner.call(frame(41, 3)) == .value(4))
            precondition(!owner.workerDescriptionMatches(held, positionedWrite: false))
            precondition(owner.workerDescriptionMatches(held, positionedWrite: true))
            precondition(owner.withWorkerDescription(4) { _, alias in
                alias.identity == held.identity && alias.slot == held.slot &&
                !alias.soleOwnerAtPin
            } == true)
            var child = owner
            child.onFork()
            precondition(!owner.workerDescriptionMatches(held, positionedWrite: false))
            precondition(child.withWorkerDescription(3) { _, inherited in
                inherited.identity == held.identity && inherited.slot == held.slot
            } == true)
            child.onExit()
            precondition(owner.call(frame(6, 4)) == .value(0))
            precondition(owner.workerDescriptionMatches(held, positionedWrite: false))
            precondition(owner.call(frame(6, 3)) == .value(0))
            precondition(owner.call(frame(5, 1, 0x202, 0o600)) == .value(3))
            precondition(!owner.workerDescriptionMatches(held, positionedWrite: false))
            precondition(owner.withWorkerDescription(3) { _, reopened in
                reopened.identity != held.identity && reopened.slot != held.slot
            } == true)
            return true
        } == true)
        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(fs.call(frame(5, 1, 0x202, 0o600)) == .value(3))
        precondition(fs.withWorkerDescription(3) { _, reopened in
            reopened.slot == oldSlot && reopened.identity != oldIdentity
        } == true)

        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(fs.call(frame(5, 1)) == .value(3))
        precondition(fs.withWorkerDescription(3) { owner, readonly in
            !readonly.writable && !readonly.canWrite && !readonly.canPwrite &&
            !owner.workerDescriptionMatches(readonly, positionedWrite: false)
        } == true)
        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(fs.call(frame(5, 1, 0x202, 0o600)) == .value(3))
        precondition(fs.call(frame(41, 3)) == .value(4))

        // CAP_READ alone removes CAP_WRITE and CAP_PWRITE on this fd.
        precondition(UserSpace.write(3000, 16) { out in
            out.put(0, (1 << 57) | 1)
            out.put(8, (1 << 58) | ((1 << 25) - 1))
        })
        precondition(fs.withWorkerDescription(3) { owner, prior in
            precondition(owner.capabilityCall(frame(533, 3, 3000)) == .value(0))
            precondition(!owner.workerDescriptionMatches(prior, positionedWrite: false))
            precondition(!owner.workerDescriptionMatches(prior, positionedWrite: true))
            return true
        } == true)
        precondition(fs.withWorkerDescription(3) { _, limited in
            !limited.canWrite && !limited.canPwrite
        } == true)
        precondition(fs.withWorkerDescription(4) { owner, alias in
            alias.canWrite && alias.canPwrite &&
            owner.workerDescriptionMatches(alias, positionedWrite: true)
        } == true)
        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(fs.call(frame(6, 4)) == .value(0))
        precondition(fs.call(frame(10, 1)) == .value(0))
        fs.onExit()
    }

    static func main() throws {
        let archive = URL(fileURLWithPath: CommandLine.arguments[1])
        Platform.world = Array(try Data(contentsOf: archive))
        Platform.machine = UInt16(Platform.world[4]) | UInt16(Platform.world[5]) << 8
        precondition(Platform.machine == 183 || Platform.machine == 62)
        precondition(World.count > 0)
        revokeConsole()
        liveKernelDevices()
        sharedMemory()
        workerDescriptionLifetime()

        var fs = Filesystem()
        func path(_ value: String) -> UInt64 {
            let bytes = Array(value.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return 1
        }
        func call(_ number: UInt64, _ x0: UInt64, _ x1: UInt64 = 0, _ x2: UInt64 = 0, _ x3: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: x0, x1: x1, x2: x2, x3: x3, x4: 0, x5: 0, x8: number))
        }
        let word = UserSpace.word
        let text = UserSpace.text
        let atcwd: UInt64 = 0xffff_ff9c
        // Unlink checks the link owner, while open checks the target owner.
        // Reusing the link's slot must not expose it as another symlink.
        do {
            let name: UInt64 = 2048
            let bytes = Array("/tmp/alias".utf8) + [0]
            UserSpace.memory.replaceSubrange(2048..<(2048 + bytes.count), with: bytes)
            func unprivileged(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0) -> ResultCode? {
                fs.call(.init(x0: a, x1: b, x2: 0, x3: 0, x4: 0, x5: 0, x8: n), uid: 1000)
            }
            precondition(call(5, path("/tmp/private"), 0xa02, 0o600) == .value(3))
            precondition(call(6, 3) == .value(0))
            precondition(call(57, .max, name) == .error(14))
            precondition(call(57, path("private"), name) == .value(0))
            precondition(unprivileged(10, name) == .error(1) && unprivileged(5, name) == .error(13))
            precondition(call(10, name) == .value(0))
            precondition(unprivileged(57, path("private"), name) == .value(0))
            precondition(unprivileged(5, name) == .error(13) && unprivileged(10, name) == .value(0))
            precondition(call(5, name, 0xa02, 0o600) == .value(3) && call(6, 3) == .value(0))
            precondition(call(58, name, 3000, 1) == .error(22))
            precondition(call(10, name) == .value(0) && call(10, path("/tmp/private")) == .value(0))
        }
        // The rescue applets are hard links. A failed load must leave
        // the running image in place, including in a descriptorless child.
        do {
            fs.bootText("/rescue/cat".utf8Span.span, uid: 0)
            precondition(call(33, path("/rescue/echo"), 2) == .error(26))
            precondition(call(33, path("/rescue/cat"), 5) == .value(0))
            precondition(call(33, path("/bin/sh"), 2) == .error(30))
            expectExecError(fs, path("/missing"), 2)
            var child = fs
            child.onFork(empty: true)
            fs.onExec()
            precondition(call(376, path("/rescue/ls"), 2) == .error(26))
            child.onExit()
            precondition(call(33, path("/rescue/cat"), 2) == .error(30))
            precondition(call(5, path("/rescue/cat")) == .value(3))
            var image: Filesystem.ExecutableFile?
            let result = fs.descriptorExecutable(3, uid: 0, identified: { image = $0 }) { _, _ in true }
            guard case .value(true) = result, let image else { preconditionFailure() }
            fs.onExec(image)
            precondition(call(6, 3) == .value(0))
            precondition(call(489, atcwd, path("/rescue/ls"), 2) == .error(26))
            fs.onExec()
        }
        precondition(call(42, 0) == nil && call(3, 0) == .value(0) && call(4, 1) == nil)
        precondition(!Filesystem.executable(path("/rescue")) && !Filesystem.executable(path("/etc/motd")))
        expectExecError(fs, path("/rescue"), 13)
        expectExecError(fs, path("/etc/motd"), 13)
        expectExecError(fs, path("/dev/console"), 13)
        expectExecError(fs, path("/bin/no-such-program"), 2)
        expectExecError(fs, path("/bin/sh/child"), 20)
        expectExecError(fs, path(String(repeating: "x", count: 256)), 63)
        expectExecError(fs, .max, 14)
        // An execute bit on a writable mount cannot turn it into a code source.
        precondition(call(5, path("/tmp/noexec"), 0xa02, 0o755) == .value(3))
        precondition(call(5, path("/tmp/noexec"), 0) == .value(4))
        func rejectDescriptor(_ fd: UInt64, _ expected: UInt64) {
            let result = fs.descriptorExecutable(fd, uid: 0) { _, _ -> Bool in
                preconditionFailure("rejected descriptor reached the executable loader")
            }
            guard case .error(let e) = result else { preconditionFailure() }
            precondition(e == expected)
        }
        rejectDescriptor(3, 9)
        rejectDescriptor(4, 13)
        precondition(call(6, 3) == .value(0) && call(6, 4) == .value(0))
        rejectDescriptor(3, 9)
        precondition(call(10, path("/tmp/noexec")) == .value(0))
        let failedLoad = fs.executableResult(path("/bin/sh")) { _ -> UInt64? in nil }
        guard case .value(nil) = failedLoad else { preconditionFailure("Loader error lost") }
        for name in ["ls", "cat", "echo", "pwd", "test", "sh"] {
            precondition(Filesystem.executable(path("/etc/..//rescue/./" + name)))
        }
        precondition(call(551, 1, 4000) == .value(0))
        precondition(word(4024, 2) == 0o020600 && word(4128, 4) == 4096 && word(4223, 2) == 0xee00)
        precondition(call(552, atcwd, path("/etc"), 4000, 0x200) == .value(0))
        precondition(word(4008, 8) == 3 && word(4024, 2) == 0o40555)
        precondition(call(499, atcwd, path("/"), 0x120000) == .value(3))
        precondition(call(92, 3, 21) == .value(0) && call(92, 3, 1) == .value(1))
        precondition(call(3, 3, 3000, 1) == .error(21))
        precondition(call(554, 3, 3000, 31, 3500) == .error(22))
        precondition(call(554, 3, 8200, 32, 3500) == .error(14))
        precondition(call(554, 3, 3000, 64, 3500) == .value(64))
        precondition(word(3500, 8) == 0 && word(3008, 8) == 32 && text(3024) == "." && text(3056) == "..")
        precondition(call(554, 3, 3000, 4096, 3500) == .value(288))
        precondition(word(3500, 8) == 64 && word(3064, 8) == 3 && word(3016, 2) == 32 && word(3018, 1) == 4)
        precondition(word(3020, 2) == 3 && text(3024) == "bin" && text(3056) == "dev")
        precondition(call(554, 3, 3000, 4096, 3500) == .value(0) && word(3500, 8) == 352)
        precondition(call(499, 3, path("etc"), 0x20000) == .value(4))
        precondition(call(499, 4, path("motd"), 0) == .value(5))
        precondition(call(551, 5, 4000) == .value(0))
        precondition(word(4024, 2) == 0o100444 && word(4112, 8) == 21)
        precondition(fs.call(.init(x0: 5, x1: 0, x2: 1, x3: 0, x4: 21, x5: 0, x8: 569)) == .error(22))
        precondition(call(3, 5, 0, 4096) == .error(14))
        precondition(call(3, 5, 3000, 4) == .value(4))
        precondition(call(3, 5, 3004, 4096) == .value(17))
        precondition(String(decoding: UserSpace.memory[3000..<3021], as: UTF8.self) == "Welcome to SwiftBSD.\n")
        precondition(call(3, 5, 0, 4096) == .value(0))
        precondition(call(554, 5, 0, 4096) == .error(20))
        precondition(call(499, 5, path("x")) == .error(20))
        precondition(call(552, 5, path(""), 4000, 0x4000) == .value(0))
        precondition(call(552, 5, path(""), 4000, 0) == .error(2))
        precondition(call(13, 4) == .value(0))
        precondition(call(326, 3000, 4) == .error(34) && call(326, 3000, 5) == .value(0) && text(3000) == "/etc")
        precondition(call(33, path("motd"), 1) == .error(13) && call(33, path("motd"), 4) == .value(0))
        precondition(call(33, path("motd"), 2) == .error(30))
        precondition(call(12, path("../rescue")) == .value(0) && fs.canExecute(path("ls")))
        precondition(call(5, path("ls")) == .value(6))
        precondition(call(3, 6, 3000, 1024) == .value(4) && word(3000, 4) == 0x464c457f)
        precondition(call(5, path("ls/")) == .error(20) && call(5, path("ls"), 0x20000) == .error(20))
        precondition(call(5, path("ls"), 1) == .error(30))
        precondition(call(5, path("nope")) == .error(2))
        precondition(call(5, path(String(repeating: "a", count: 256))) == .error(63))
        precondition(call(5, .max) == .error(14))
        fs.onExec()
        precondition(call(551, 3, 4000) == .error(9) && call(551, 4, 4000) == .value(0))
        precondition(call(6, 4) == .value(0) && call(6, 4) == .error(9))
        precondition(call(6, 5) == .value(0) && call(6, 6) == .value(0))
        // The loader requests O_CLOEXEC | O_VERIFY and consumes file-backed
        // mappings from the same bytes that read(2) and stat(2) describe.
        for i in 0..<World.count {
            _ = World.withEntry(i) { name, data in
                let fullPath = String(decoding: (0..<name.count).map { name[$0] }, as: UTF8.self)
                let executable = ["/bin/", "/sbin/", "/usr/bin/", "/libexec/"].contains { fullPath.hasPrefix($0) }
                precondition(fs.canExecute(path(fullPath)) == executable)
                if executable {
                    precondition(fs.withExecutable(path(fullPath)) { $0.count } == data.count)
                }
                precondition(call(499, atcwd, path(fullPath), 0x300000) == .value(3))
                precondition(call(551, 3, 4000) == .value(0) && word(4112, 8) == data.count)
                precondition(fs.permitsExecution(3))
                precondition(fs.withContents(3) { $0.count } == data.count)
                let n = min(data.count, 4)
                precondition(call(3, 3, 3000, 4) == .value(UInt64(n)))
                for j in 0..<n { precondition(UserSpace.memory[3000 + j] == data[j]) }
                precondition(call(6, 3) == .value(0))
                precondition(fs.withContents(3) { $0.count } == nil)
            }
        }
        precondition(call(5, path("/libexec"), 0x20000) == .value(3))
        precondition(call(554, 3, 3000, 64) == .value(64))
        precondition(call(554, 3, 3000, 39) == .error(22))
        precondition(call(554, 3, 3000, 40) == .value(40))
        precondition(text(3024) == "ld-elf.so.1" && word(3016, 2) == 40 && word(3018, 1) == 8)
        precondition(call(6, 3) == .value(0))
        precondition(call(6, 1) == .value(0) && call(4, 1) == .error(9))
        precondition(call(5, path("/etc/motd")) == .value(1) && call(4, 1) == .error(9))

        for fd in 3...18 { precondition(call(5, path(".")) == .value(UInt64(fd))) }
        precondition(call(5, path(".")) == .error(24))
        // init closes inherited descriptors, opens a nonblocking console,
        // changes to blocking input, acquires the terminal and runs login_tty.
        precondition(call(575, 0, 0xffff_ffff) == .value(0))
        precondition(call(551, 0, 4000) == .error(9))
        precondition(call(5, path("/dev/tty"), 2) == .error(6))
        precondition(call(5, path("/dev/console"), 6) == .value(0))
        precondition(call(92, 0, 3) == .value(6))
        precondition(call(3, 0, 3000, 1) == .error(35))
        precondition(call(41, 0) == .value(1))
        precondition(call(92, 1, 4, 2) == .value(0) && call(92, 0, 3) == .value(2))
        precondition(call(54, 0, 0x20007461) == .error(1))
        fs.newSession(2)
        precondition(call(54, 0, 0x20007461) == .value(0))
        precondition(call(54, 0, 0x40047463, 3000) == .value(0) && word(3000, 4) == 2)
        precondition(call(90, 0, 0) == .value(0) && call(90, 0, 2) == .value(2))
        precondition(call(54, 2, 0x4004741a, 3000) == .value(0) && word(3000, 4) == 0)
        precondition(call(54, 0, 0x4004741a, 8190) == .error(14))
        precondition(call(54, 0, 0x40087468, 3000) == .value(0) && word(3000, 8) == 24 | (80 << 16))
        UserSpace.memory[3000] = 30
        UserSpace.memory[3002] = 132
        precondition(call(54, 2, 0x80087467, 3000) == .value(0))
        precondition(Filesystem.resizedConsole()?.group == 2)
        precondition(call(54, 2, 0x80087467, 3000) == .value(0))
        precondition(Filesystem.resizedConsole() == nil)
        precondition(call(54, 0, 0x80087467, 8190) == .error(14))
        precondition(call(54, 0, 0x40087468, 3100) == .value(0) && word(3100, 8) == 30 | (132 << 16))
        precondition(call(54, 2, 0x402c7413, 3000) == .value(0))
        precondition(word(3000, 4) == 0x100 && word(3012, 4) == 0x10b)
        precondition(word(3016, 1) == 4 && word(3040, 4) == 115200)
        precondition(call(54, 2, 0x402c7413, 8190) == .error(14))
        precondition(call(54, 0, 123) == .error(25))
        UserSpace.input = [97, 98, 127, 99, 13, 4]
        precondition(call(3, 0, 3000, 1) == .value(1) && word(3000, 1) == 97)
        precondition(call(3, 0, 3000, 8) == .value(2) && word(3000, 2) == 0x0a63)
        precondition(call(3, 0, 3000, 8) == .value(0))
        precondition(UserSpace.output == [97, 98, 8, 32, 8, 99, 10])

        precondition(call(54, 0, 0x40047477, 3000) == .value(0) && word(3000, 4) == 2)
        UserSpace.memory[3000] = 3
        precondition(call(54, 0, 0x80047476, 3000) == .value(0))
        precondition(call(54, 0, 0x40047477, 3000) == .value(0) && word(3000, 4) == 3)
        precondition(call(54, 0, 0x402c7413, 3000) == .value(0))
        UserSpace.memory[3004] = 3   // OPOST, ONLCR
        UserSpace.memory[3012] = 0   // no echo
        UserSpace.memory[3013] = 0   // no ICANON
        precondition(call(54, 0, 0x802c7415, 3000) == .value(0))
        UserSpace.input = [122, 4]
        UserSpace.output = []
        precondition(call(3, 0, 3000, 8) == .value(1) && word(3000, 1) == 122)
        precondition(call(3, 0, 3000, 8) == .value(1) && word(3000, 1) == 4)
        precondition(UserSpace.output.isEmpty)
        fs.writeConsole(10)
        precondition(UserSpace.output == [13, 10])
        precondition(call(5, path("/dev/null"), 2) == .value(3))
        precondition(call(3, 3, 3000, 120) == .value(0))
        precondition(call(4, 3, 3000, 120) == .value(120))
        precondition(call(54, 3, 0x402c7413, 3000) == .error(25))
        precondition(call(5, path("/etc/motd")) == .value(4))
        precondition(call(92, 4, 17, 10) == .value(10))
        precondition(call(3, 10, 3000, 1) == .value(1) && word(3000, 1) == 87)
        precondition(call(3, 4, 3000, 1) == .value(1) && word(3000, 1) == 101)
        fs.onExec()
        precondition(call(3, 10, 3000, 1) == .error(9))
        precondition(call(3, 4, 3000, 1) == .value(1) && word(3000, 1) == 108)

        // Shared /tmp, umask, offsets, zero filling and lifetime through
        // unlink, fork, and close-on-exec. The freed name may be reused
        // immediately without changing the old description's contents.
        fs.onExit()
        fs = Filesystem()
        precondition(call(60, 0o027) == .value(0o022))
        precondition(call(5, path("/tmp/a"), 0x602, 0o666) == .value(3))
        precondition(!fs.permitsExecution(3) && !fs.permitsExecution(0))
        precondition(call(551, 3, 4000) == .value(0) && word(4024, 2) == 0o100640)
        precondition(call(5, path("/tmp/a"), 0xa01) == .error(17))
        precondition(call(5, path("/etc/a"), 0x201) == .error(30))
        precondition(call(5, path("/tmp/not/a"), 0x201) == .error(2))
        precondition(call(5, path("/tmp/a/"), 0x201) == .error(20))
        precondition(call(4, 3, path("abcdef"), 6) == .value(6))
        precondition(call(124, 3, 0o755) == .value(0))
        expectExecError(fs, path("/tmp/a"), 13) // writable noexec mount, even as root
        precondition(call(4, 3, 0, 1) == .error(14))
        precondition(call(478, 3, 0, 1) == .value(6))
        precondition(call(480, 3, 2) == .value(0) && call(3, 3, 3000, 4) == .value(0))
        precondition(call(4, 3, path("g"), 1) == .value(1))
        precondition(call(475, 3, 3000, 16, 0) == .value(7) && word(3000, 7) == 0x67000000006261)
        precondition(call(478, 3, .max, 2) == .value(6))
        precondition(call(478, 3, UInt64(Int.max), 1) == .error(22))
        precondition(call(478, 3, 0, 1) == .value(6))
        precondition(call(5, path("/tmp/a"), 9) == .value(4))
        precondition(call(4, 4, path("h"), 1) == .value(1))
        precondition(call(3, 3, 3000, 2) == .value(2) && word(3000, 2) == 0x6867)
        precondition(call(6, 4) == .value(0))
        var child = fs
        child.onFork()
        precondition(call(10, path("/tmp/a")) == .value(0))
        precondition(call(551, 3, 4000) == .value(0) && word(4016, 8) == 0)
        precondition(call(6, 3) == .value(0) && call(5, path("/tmp/a")) == .error(2))
        precondition(call(499, atcwd, path("/tmp/a"), 0x100202, 0o600) == .value(3))
        precondition(child.call(.init(x0: 3, x1: 3000, x2: 2, x3: 6, x4: 0, x5: 0, x8: 475)) == .value(2))
        precondition(word(3000, 2) == 0x6867)
        child.onExit()
        precondition(call(3, 3, 3000, 2) == .value(0))
        precondition(call(478, 3, 65535, 0) == .value(65535))
        precondition(call(4, 3, path("AB"), 2) == .value(1))
        precondition(call(4, 3, 1, 1) == .error(27))
        precondition(call(480, 3, .max) == .error(22) && call(480, 3, 65537) == .error(27))
        precondition(call(475, 3, 3000, 4, 65532) == .value(4) && word(3000, 4) == 0x41000000)
        fs.onExec()
        precondition(call(6, 3) == .error(9))
        precondition(call(5, path("/tmp"), 0x20000) == .value(3))
        precondition(call(503, 3, path("a")) == .value(0))
        for i in 0..<32 {
            precondition(call(499, 3, path("file\(i)"), 0x201, 0o600) == .value(4))
            precondition(call(6, 4) == .value(0))
        }
        precondition(call(499, 3, path("extra"), 0x201, 0o600) == .error(28))
        precondition(call(554, 3, 3000, 4096) == .value(1088))
        precondition(text(3088) == "file0")
        for i in 0..<32 { precondition(call(503, 3, path("file\(i)")) == .value(0)) }
        precondition(call(6, 3) == .value(0))

        // pipe2 must install both descriptors or neither. Repeated bad
        // copyout must not consume descriptors or exhaust the pipe table.
        precondition(call(542, 3000, 2) == .error(22))
        for _ in 0..<8 { precondition(call(542, 8190, 0) == .error(14)) }
        for i in 3...17 { precondition(call(41, 0) == .value(UInt64(i))) }
        precondition(call(542, 3000, 0) == .error(24))
        precondition(call(41, 0) == .value(18))
        precondition(call(575, 3, .max) == .value(0))

        // Both FreeBSD endpoints are readable and writable. F_GETFD is
        // per descriptor, while duplicates share their open description.
        precondition(call(542, 3000, 0x100004) == .value(0))
        precondition(word(3000, 4) == 3 && word(3004, 4) == 4)
        precondition(call(92, 3, 1) == .value(1) && call(92, 4, 3) == .value(6))
        precondition(call(41, 3) == .value(5) && call(92, 5, 1) == .value(0))
        precondition(call(92, 5, 4, 2) == .value(0) && call(92, 3, 3) == .value(2))
        precondition(call(478, 3, 0, 0) == .error(29))
        precondition(call(4, 4, path("data"), 4) == .value(4))
        precondition(call(54, 5, 0x4004667f, 3000) == .value(0) && word(3000, 4) == 4)
        precondition(call(551, 3, 4000) == .value(0))
        precondition(word(4024, 2) == 0o010000 && word(4016, 8) == 0 && word(4112, 8) == 4)
        precondition(call(3, 5, 3000, 2) == .value(2) && word(3000, 2) == 0x6164)
        precondition(call(4, 3, path("ok"), 2) == .value(2))
        precondition(call(3, 4, 3000, 2) == .value(2) && word(3000, 2) == 0x6b6f)
        fs.onExec()
        precondition(call(3, 3, 3000, 1) == .error(9) && call(4, 4, 3000, 1) == .error(9))
        precondition(call(3, 5, 3000, 4) == .value(2) && word(3000, 2) == 0x6174)
        precondition(call(3, 5, 3000, 4) == .value(0) && call(4, 5, 3000, 1) == .error(32))
        precondition(call(6, 5) == .value(0))

        // Keep the writer alive across parent close. A CLOFORK descriptor
        // is dropped only in the child, while its ordinary dup survives.
        precondition(call(542, 3000, 0x8000004) == .value(0))
        precondition(call(92, 3, 1) == .value(4) && call(92, 4, 1) == .value(4))
        precondition(call(90, 4, 8) == .value(8))
        child = fs
        child.onFork()
        func childCall(_ number: UInt64, _ fd: UInt64, _ address: UInt64, _ count: UInt64) -> ResultCode? {
            child.call(.init(x0: fd, x1: address, x2: count, x3: 0, x4: 0, x5: 0, x8: number))
        }
        precondition(childCall(4, 4, 1, 1) == .error(9))
        precondition(childCall(3, 3, 1, 1) == .error(9))
        precondition(call(6, 4) == .value(0) && call(6, 8) == .value(0))
        precondition(call(3, 3, 3000, 8) == .error(35))
        precondition(childCall(4, 8, path("hi"), 2) == .value(2))
        child.onExit()
        precondition(call(3, 3, 3000, 8) == .value(2) && word(3000, 2) == 0x6968)
        precondition(call(3, 3, 3000, 8) == .value(0))
        precondition(call(6, 3) == .value(0))
        fs.onExit()

        // A cooperative read preserves incomplete canonical input across
        // retries. Nonblocking descriptors report EAGAIN to the process.
        fs = Filesystem()
        func frame(_ number: UInt64, _ fd: UInt64, _ address: UInt64 = 3000,
                   _ count: UInt64 = 8) -> UserFrame {
            .init(x0: fd, x1: address, x2: count, x3: 0, x4: 0, x5: 0, x8: number)
        }
        let console = frame(3, 0)
        UserSpace.input = [97, 98]
        UserSpace.output = []
        precondition(fs.call(console, mayYield: true) == .error(35) && fs.shouldBlock(console))
        precondition(fs.call(console, mayYield: true) == .error(35) && UserSpace.output == [97, 98])
        UserSpace.input = [13]
        precondition(fs.call(console, mayYield: true) == .value(3) && word(3000, 3) == 0x0a6261)
        precondition(call(92, 0, 4, 4) == .value(0))
        precondition(fs.call(console, mayYield: true) == .error(35) && !fs.shouldBlock(console))
        precondition(!fs.shouldBlock(frame(4, 1)) && !fs.shouldBlock(frame(3, .max)))

        // Check FreeBSD's eight-byte pollfd encoding and overwrite only
        // revents. Negative descriptors are ignored, invalid ones count.
        func pollfd(_ i: Int, _ fd: Int32, _ events: UInt16) {
            let start = 2000 + i * 8
            for j in 0..<4 { UserSpace.memory[start + j] = UInt8(truncatingIfNeeded: fd >> (8 * j)) }
            UserSpace.memory[start + 4] = UInt8(truncatingIfNeeded: events)
            UserSpace.memory[start + 5] = UInt8(events >> 8)
            UserSpace.memory[start + 6] = 255
            UserSpace.memory[start + 7] = 255
        }
        func revents(_ i: Int) -> UInt64 { word(2006 + i * 8, 2) }
        precondition(call(209, .max, 0) == .value(0) && call(209, .max, 1) == .error(14))
        precondition(call(209, 2000, 1025) == .error(22) && call(209, 8185, 1) == .error(14))
        precondition(call(5, path("/etc/motd")) == .value(3))
        precondition(call(5, path("/tmp/poll"), 0x206, 0o600) == .value(4))
        precondition(call(5, path("/dev/null"), 2) == .value(5))
        precondition(call(5, path("/")) == .value(6))
        for i in 0..<8 {
            pollfd(i, [-1, 17, 0, 1, 3, 4, 5, 6][i], [1, 0, 0x41, 4, 1, 0x47, 5, 1][i])
        }
        UserSpace.input = [120]
        UserSpace.output = []
        precondition(call(209, 2000, 8) == .value(6))
        precondition(word(2000, 6) == 0x1ffff_ffff)
        precondition((0..<8).map(revents) == [0, 0x20, 0, 4, 1, 0x45, 5, 1])
        precondition(UserSpace.output == [120])
        UserSpace.input = [13]
        precondition(fs.poll(frame(209, 2000, 8)) == .value(7) && revents(2) == 0x41)
        precondition(call(209, 2016, 1) == .value(1) && UserSpace.output == [120, 10])
        precondition(call(3, 0, 3000, 8) == .value(2) && word(3000, 2) == 0x0a78)
        UserSpace.input = [4]
        precondition(call(209, 2016, 1) == .value(1) && call(3, 0, 3000, 8) == .value(0))
        precondition(call(209, 2016, 1) == .value(0) && revents(2) == 0)
        precondition(call(10, path("/tmp/poll")) == .value(0))
        precondition(call(575, 3, .max) == .value(0))

        // Inherited descriptors share offsets and file status flags,
        // while FD_CLOEXEC is private and a fresh open is independent.
        precondition(call(5, path("/etc/motd")) == .value(3))
        precondition(call(41, 3) == .value(4))
        precondition(call(5, path("/etc/motd")) == .value(5))
        precondition(!fs.shouldBlock(frame(3, 3)))
        child = fs
        child.onFork()
        precondition(childCall(3, 4, 3000, 2) == .value(2) && word(3000, 2) == 0x6557)
        precondition(call(3, 3, 3000, 1) == .value(1) && word(3000, 1) == 108)
        precondition(childCall(478, 3, 0, 1) == .value(3))
        precondition(childCall(92, 4, 4, 4) == .value(0) && call(92, 3, 3) == .value(4))
        precondition(call(92, 5, 3) == .value(0))
        precondition(childCall(92, 3, 2, 1) == .value(0) && call(92, 3, 1) == .value(0))
        precondition(call(6, 4) == .value(0))
        child.onExec()
        precondition(childCall(3, 3, 3000, 1) == .error(9))
        precondition(childCall(3, 5, 3000, 1) == .value(1) && word(3000, 1) == 87)
        child.onExit()
        precondition(call(3, 3, 3000, 1) == .value(1) && word(3000, 1) == 99)
        precondition(call(3, 5, 3000, 1) == .value(1) && word(3000, 1) == 101)
        precondition(call(575, 3, .max) == .value(0))

        // Only blocking pipe operations should be parked. Change
        // O_NONBLOCK via an inherited alias while the queue is full.
        precondition(call(542, 3000, 0) == .value(0))
        let reader = frame(3, 3)
        let writer = frame(4, 4, 1, 1)
        let vector = frame(121, 4, 3000, 1)
        precondition(fs.call(reader) == .error(35) && fs.shouldBlock(reader))
        for _ in 0..<4 { precondition(call(4, 4, 1, 4096) == .value(4096)) }
        for i in 0..<16 { UserSpace.memory[3000 + i] = i == 0 || i == 8 ? 1 : 0 }
        precondition(fs.call(writer) == .error(35) && fs.shouldBlock(writer))
        precondition(fs.call(vector) == .error(35) && fs.shouldBlock(vector))
        child = fs
        child.onFork()
        precondition(childCall(92, 4, 4, 4) == .value(0))
        precondition(fs.call(writer) == .error(35) && !fs.shouldBlock(writer))
        precondition(fs.call(vector) == .error(35) && !fs.shouldBlock(vector))
        child.onExit()
        // Freeing one byte does not make the endpoint writable for
        // poll, or allow a two-byte writev to commit only one vector.
        pollfd(0, 3, 0x41)
        pollfd(1, 4, 4)
        precondition(call(3, 3, 1000, 1) == .value(1))
        for i in 0..<16 { UserSpace.memory[3016 + i] = UserSpace.memory[3000 + i] }
        precondition(call(121, 4, 3000, 2) == .error(35))
        precondition(call(54, 3, 0x4004667f, 4000) == .value(0) && word(4000, 4) == 16383)
        precondition(call(209, 2000, 2) == .value(1) && revents(0) == 0x41 && revents(1) == 0)
        precondition(call(3, 3, 1000, 511) == .value(511))
        precondition(call(209, 2000, 2) == .value(2) && revents(1) == 4)
        precondition(call(121, 4, 3000, 2) == .value(2))
        precondition(call(6, 4) == .value(0))
        pollfd(0, 3, 0x45)
        pollfd(1, 3, 0)
        precondition(call(209, 2000, 2) == .value(2) && revents(0) == 0x51 && revents(1) == 0x10)
        precondition(call(575, 3, .max) == .value(0))

        // Retry a vectored read after replacing the fd with a nonblocking
        // pipe. The waiter owns one reference across any number of retries.
        precondition(call(542, 3000, 0) == .value(0))
        let readv = frame(120, 3, 3000, 1)
        for i in 0..<16 { UserSpace.memory[3000 + i] = i == 0 || i == 8 ? 1 : 0 }
        var pinned: Int?, timeout: UInt64?
        precondition(fs.call(readv) == .error(35))
        precondition(fs.waitForIO(readv, held: &pinned, deadline: &timeout))
        guard let slot = pinned else { preconditionFailure() }
        precondition(call(6, 3) == .value(0) && call(542, 4000, 4) == .value(0))
        precondition(fs.resumeIO(slot, readv, uid: 0, pid: 1) == .error(35))
        precondition(fs.waitForIO(readv, held: &pinned, deadline: &timeout) && pinned == slot)
        precondition(call(4, 4, 1000, 1) == .value(1))
        precondition(fs.resumeIO(slot, readv, uid: 0, pid: 1) == .value(1))
        Filesystem.releaseIO(slot)
        precondition(call(3, 4, 1000, 1) == .value(0))
        precondition(fs.call(readv) == .error(35) && !fs.shouldBlock(readv))
        precondition(call(575, 3, .max) == .value(0))

        // Fill the shared description table without exhausting this
        // process's fd slots. Failed creates must leave no inode behind.
        for _ in 0..<100 { precondition(Filesystem.executable(path("/bin/sh"))) }
        var owners: [Filesystem] = []
        let open = frame(5, path("/etc/motd"), 0, 0)
        for i in 0..<8 {
            var owner = fs
            owner.onFork()
            for j in 0..<(i == 7 ? 13 : 16) {
                precondition(owner.call(open) == .value(UInt64(3 + j)))
            }
            owners.append(owner)
        }
        precondition(call(5, path("/tmp/full"), 0x201, 0o600) == .error(23))
        precondition(call(33, path("/tmp/full")) == .error(2))
        precondition(call(41, 1) == .value(3))
        precondition(owners[0].call(frame(6, 3)) == .value(0))
        precondition(call(542, 3000, 0) == .error(23))
        precondition(owners[0].call(frame(6, 4)) == .value(0))
        precondition(call(542, 3000, 0) == .value(0))
        for i in owners.indices { owners[i].onExit() }
        fs.onExit()
        notifications()
        timerDescriptors()
        semaphores()
        sysvSemaphores()
        extendedAttributes()
        accessLists()
        asynchronousIO()
        advisoryLocks()
        fileOperations()
        copyRange()
        localSockets()
        namedPipes()
        temporaryDirectories()
        pathCalls()
        rootChanges()
        terminalOwnership()
        timestamps()
        try fullFilesystem()
        volatileHandles()
        print("Filesystem tests passed")
    }

    static func asynchronousIO() {
        var fs = Filesystem()
        var aio = AsyncIO()
        defer { aio.discard(); fs.onExit() }
        var end: UInt64?
        var now: UInt64 = 20
        func file(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: n))
        }
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> ResultCode? {
            let r = UserFrame(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: n)
            let result = aio.call(r, fs: fs, deadline: &end, limit: 4096, now: now, hz: 1000)
            if result != nil { end = nil }
            return result
        }
        func put(_ at: Int, _ n: UInt64) {
            for i in 0..<8 { UserSpace.memory[at + i] = UInt8(truncatingIfNeeded: n >> (8 * i)) }
        }
        func block(_ at: Int, _ fd: UInt64 = 4, data: UInt64 = 256, count: UInt64 = 4) {
            for i in 0..<160 { UserSpace.memory[at + i] = 0 }
            put(at, fd)
            put(at + 16, data)
            put(at + 24, count)
        }
        func path(_ name: String) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return 1
        }
        let word = UserSpace.word
        precondition(call(315, 0) == .error(35))
        // AIO memory locking ignores the descriptor and reports the
        // service-time limit error through the normal completion queue.
        block(512, .max, data: 4096)
        precondition(call(543, 512) == .value(0) && aio.pending)
        aio.service(limit: 0)
        precondition(call(317, 512) == .value(12) && call(314, 512) == .error(12))
        precondition(call(543, 512) == .value(0))
        aio.service(limit: 4096)
        precondition(call(314, 512) == .value(0))
        precondition(file(5, path("/tmp/aio"), 0xa02, 0o600) == .value(3))
        precondition(file(41, 3) == .value(4))
        precondition(file(10, 1) == .value(0))
        put(256, 0x44434241)
        block(512, 3)
        precondition(call(256, 512) == .value(0) && aio.pending)
        precondition(call(256, 512) == .error(22))
        precondition(call(317, 512) == .value(36) && word(576, 8) == 36)
        precondition(call(314, 512) == .error(22))
        // Replacing the descriptor or control block cannot retarget the I/O.
        precondition(file(6, 3) == .value(0))
        precondition(file(5, path("/tmp/other"), 0xa02, 0o600) == .value(3))
        put(512 + 16, 0)
        aio.service(limit: 4096)
        precondition(!aio.pending && call(317, 512) == .value(0))
        precondition(file(3, 3, 320, 4) == .value(0))
        precondition(file(3, 4, 320, 4) == .value(4) && word(320, 4) == 0x44434241)
        precondition(call(359, 8190) == .error(14))
        precondition(call(359, 400) == .value(4) && word(400, 8) == 512)
        precondition(word(568, 8) == 4 && word(576, 8) == 0)
        precondition(call(314, 512) == .error(22))

        // Capture the iovecs at submission, and exercise LIO_FOFFSET.
        block(512, data: 320, count: 2)
        put(560, 0x45)
        put(320, 258); put(328, 2); put(336, 256); put(344, 2)
        put(416, 512); put(424, 0)
        precondition(call(257, 0, 416, 2) == .value(0))
        put(320, 0)
        precondition(call(315, 416, 2) == .value(0))
        precondition(call(314, 512) == .value(4))
        precondition(file(478, 4, 0, 1) == .value(8))
        precondition(file(478, 4, 4) == .value(4))
        precondition(file(3, 4, 320, 4) == .value(4) && word(320, 4) == 0x42414443)

        block(512, data: 8191)
        precondition(call(255, 512) == .value(0))
        aio.service(limit: 4096)
        precondition(call(317, 512) == .value(14) && call(314, 512) == .error(14))
        block(512, 99)
        precondition(call(255, 512) == .error(9) && call(317, 512) == .value(9))
        block(512)
        put(592, 3)
        precondition(call(255, 512) == .error(45))
        put(592, 0); put(520, .max)
        precondition(call(255, 512) == .error(22))
        precondition(call(465, 0, 512) == .error(22))
        precondition(call(316, 99) == .error(9))
        precondition(call(315, 8191, 2) == .error(14))
        precondition(call(257, 0, 416, 17) == .error(22))

        // Two finite retries use a single absolute deadline.
        put(448, 0); put(456, 5_000_000)
        precondition(call(359, 400, 448) == nil && end == 25)
        now = 24
        precondition(call(359, 400, 448) == nil && end == 25)
        now = 25
        precondition(call(359, 400, 448) == .error(35) && word(400, 8) == 0)
        put(456, 1_000_000_000)
        precondition(call(359, 400, 448) == .error(22))

        // Canceled requests are terminal completions and still require reaping.
        for i in 0..<17 {
            let key = 512 + 160 * i
            block(key)
            precondition(call(256, UInt64(key)) == (i < 16 ? .value(0) : .error(35)))
        }
        precondition(call(316, 4, 512) == .value(1))
        precondition(call(317, 512) == .value(85))
        precondition(call(314, 512) == .error(85))
        precondition(call(316, 4) == .value(1) && call(316, 4) == .value(3))
        precondition(file(6, 4) == .value(0))
        precondition(file(10, path("/tmp/other")) == .value(0) && file(6, 3) == .value(0))
        precondition(fs.temporaryUsage.used == 1)
        aio.discard()
        precondition(fs.temporaryUsage.used == 0)
    }

    static func extendedAttributes() {
        var fs = Filesystem()
        defer { fs.onExit() }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, _ e: UInt64 = 0, uid: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: e, x5: 0, x8: number), uid: uid)
        }
        func store(_ at: Int, _ text: String) {
            let bytes = Array(text.utf8) + [0]
            UserSpace.memory.replaceSubrange(at..<(at + bytes.count), with: bytes)
        }
        store(1, "/tmp/attr")
        store(100, "one")
        store(110, "two")
        store(120, "")
        store(200, String(repeating: "a", count: 256))
        UserSpace.memory.replaceSubrange(512..<516, with: [UInt8(0xff), 0, 1, 2])
        precondition(call(371, 3, 1, 100, 512, 4) == .error(9))
        precondition(call(356, 1, 1, 100, 512, 4) == .error(2))
        // O_RDONLY concerns file contents. Vnode permissions control attributes.
        precondition(call(5, 1, 0xa00, 0o600) == .value(3))
        precondition(call(371, 3, 1, 100, 512, 4) == .value(4))
        precondition(call(357, 1, 1, 100, 600, 2) == .value(2))
        precondition(UserSpace.word(600, 2) == 255)
        precondition(call(371, 3, 1, 110, 512, 3) == .value(3))
        precondition(call(437, 3, 1) == .value(8))
        precondition(call(438, 1, 1, 600, 6) == .value(6))
        precondition(UserSpace.memory[600..<606].elementsEqual([3, 116, 119, 111, 3, 111]))
        precondition(call(371, 3, 1, 100, 512, 480) == .value(480))
        precondition(call(372, 3, 1, 100) == .value(480))
        precondition(call(437, 3, 1, 600, 8) == .value(8))
        precondition(UserSpace.memory[600..<608].elementsEqual([3, 111, 110, 101, 3, 116, 119, 111]))
        precondition(call(372, 3, 1, 110, 600, 3) == .value(3))
        precondition(UserSpace.word(600, 3) == 0x0100ff)
        precondition(call(371, 3, 1, 100, 0, 0) == .value(0))
        precondition(call(357, 1, 1, 100) == .value(0))
        precondition(call(358, 1, 1, 100) == .value(0))
        precondition(call(358, 1, 1, 100) == .error(87))
        precondition(call(357, 1, 1, 110) == .value(3))

        // Invalid inputs never destroy a previously stored value.
        precondition(call(356, 1, 1, 110, 512, 8192) == .error(28))
        precondition(call(356, 1, 1, 110, 512, .max) == .error(22))
        precondition(call(357, 1, 1, 110, 0, .max) == .error(22))
        precondition(call(437, 3, 1, 0, .max) == .error(22))
        precondition(call(356, 1, 1, 110, 8191, 2) == .error(14))
        precondition(call(356, 1, 1, 0, 512, 1) == .error(14))
        precondition(call(356, 1, 1, 120, 512, 1) == .error(22))
        precondition(call(356, 1, 1, 200, 512, 1) == .error(63))
        precondition(call(356, 1, 1, 201, 512, 1) == .value(1))
        precondition(call(357, 1, 1, 201, 201, 1) == .value(1))
        precondition(call(357, 1, 1, 110, 8191, 2) == .error(14))
        precondition(call(437, 3, 1, 8191, 2) == .error(14))
        precondition(call(357, 1, 1, 110, 600, 3) == .value(3))
        precondition(UserSpace.word(600, 3) == 0x0100ff)
        precondition(call(357, 1, 1, 110, uid: 1000) == .error(13))
        precondition(call(373, 3, 1, 110, uid: 1000) == .error(13))
        precondition(call(437, 3, 2, uid: 1000) == .error(1))
        precondition(call(437, 3, 3) == .error(1))
        precondition(call(371, 3, 2, 110, 512, 1) == .value(1))
        precondition(call(437, 3, 2) == .value(4))

        // Unlink detaches a name, but an open vnode retains its attributes.
        precondition(call(10, 1) == .value(0))
        precondition(call(372, 3, 1, 110) == .value(3))
        precondition(call(372, 3, 2, 110) == .value(1))
        precondition(call(6, 3) == .value(0))
        precondition(call(5, 1, 0xa00, 0o600) == .value(3))
        precondition(call(437, 3, 1) == .value(0) && call(437, 3, 2) == .value(0))
        precondition(call(10, 1) == .value(0))
        store(1, "/tmp")
        precondition(call(356, 1, 1, 110, 512, 1) == .value(1))
        precondition(call(357, 1, 1, 110) == .value(1))
        precondition(call(358, 1, 1, 110) == .value(0))
    }

    static func accessLists() {
        var fs = Filesystem()
        defer { fs.onExit() }
        let path: UInt64 = 1, buffer: UInt64 = 512
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  uid: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: n), uid: uid)
        }
        func name(_ path: String) {
            let bytes = Array(path.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
        }
        func put(_ offset: Int, _ value: UInt64) {
            var bytes = UserSpace.memory.mutableSpan
            bytes.put(512 + offset, value, width: 4)
        }
        func entry(_ index: Int, _ tag: UInt64, _ bits: UInt64, _ id: UInt64 = 0xffff_ffff) {
            put(24 + index * 16, tag)
            put(28 + index * 16, id)
            put(32 + index * 16, bits)
        }
        name("/etc/motd")
        precondition(call(347, path, 2, buffer) == .error(45))
        precondition(call(191, path, 59) == .value(0))
        name("/tmp/acl")
        precondition(call(349, 3, 2, buffer) == .error(9))
        precondition(call(347, path, 2, buffer) == .error(2))
        fs.groups = GroupSet(77)
        precondition(call(5, path, 0x202, 0o600) == .value(3))
        precondition(call(191, path, 59) == .value(1) && call(192, 3, 60) == .value(254))
        precondition(call(192, 3, 64) == .value(0))
        precondition(call(349, 3, 4, buffer) == .error(22))
        precondition(call(349, 3, 2, 0) == .error(14))
        precondition(call(350, 3, 2, 8100) == .error(14))
        put(0, 32)
        precondition(call(349, 3, 2, buffer) == .error(22))
        put(0, 254)
        precondition(call(349, 3, 2, buffer) == .value(0))
        precondition(UserSpace.word(516, 4) == 3 && UserSpace.word(544, 4) == 6)
        precondition(UserSpace.word(512 + 4080, 8) == 0)
        put(4, 33)
        precondition(call(354, 3, 2, buffer) == .error(22))
        put(4, 6)
        entry(0, 1, 6)
        entry(1, 2, 0, 100)
        entry(2, 4, 2)
        entry(3, 8, 4, 42)
        entry(4, 16, 6)
        entry(5, 32, 7)
        precondition(call(354, 3, 2, buffer, uid: 100) == .value(0))
        precondition(call(350, 3, 2, buffer, uid: 100) == .error(1))
        precondition(call(350, 3, 2, buffer) == .value(0))
        // No partial mutation on invalid IDs, permissions or missing mask.
        for (offset, bad, good) in [(44, 0xffff_ffff, 100), (48, 8, 0), (88, 4, 16)] {
            put(offset, UInt64(bad))
            precondition(call(350, 3, 2, buffer) == .error(22))
            put(offset, UInt64(good))
        }
        put(52, 0x0001_0100) // ignored NFSv4 fields in a POSIX.1e entry
        precondition(call(354, 3, 2, buffer) == .value(0))
        precondition(call(350, 3, 2, buffer) == .value(0))
        precondition(call(349, 3, 2, buffer) == .value(0) && UserSpace.word(564, 4) == 0)
        fs.groups.insert(42)
        precondition(call(33, path, 4, uid: 100) == .error(13))
        precondition(call(33, path, 4, uid: 101) == .value(0))
        precondition(call(33, path, 2, uid: 101) == .value(0))
        precondition(call(33, path, 6, uid: 101) == .error(13)) // no group union
        precondition(call(33, path, 1, uid: 101) == .error(13)) // no OTHER fallback
        fs.groups = GroupSet(41)
        precondition(call(33, path, 1, uid: 101) == .value(0))

        // Old layout has no max count. The same ACL is visible via both ABIs.
        precondition(call(349, 3, 0, buffer) == .value(0))
        precondition(UserSpace.word(512, 4) == 6 && UserSpace.word(532, 4) == 100)
        put(4 + 4 * 12 + 8, 4)
        precondition(call(350, 3, 0, buffer) == .value(0))
        precondition(call(551, 3, 5000) == .value(0) && UserSpace.word(5024, 2) == 0o100647)
        name("/tmp")
        precondition(call(348, path, 1, buffer) == .value(0))
        precondition(call(351, path, 3) == .value(0))
        name("/tmp/acl")
        precondition(call(6, 3) == .value(0) && call(10, path) == .value(0))
        precondition(call(5, path, 0x202, 0o600) == .value(3))
        precondition(call(349, 3, 0, buffer) == .value(0) && UserSpace.word(512, 4) == 3)
        precondition(call(10, path) == .value(0))
    }

    static func notifications() {
        var fs = Filesystem()
        defer { fs.onExit() }
        let word = UserSpace.word
        let cwd: UInt64 = 0xffff_ff9c
        func path(_ str: String) -> UInt64 {
            let bytes = Array(str.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return 1
        }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, uid: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: number), uid: uid)
        }
        UserSpace.memory.replaceSubrange(400..<404, with: [UInt8(1), 0, 0, 0])
        precondition(call(577, 2, 400, 4) == .error(22))
        precondition(call(577, 2, 400, 8) == .error(22))
        precondition(call(577, 2, 8190, 4) == .error(14))
        UserSpace.memory[400] = 0
        precondition(call(577, 2, 400, 4) == .value(3))
        let read = UserFrame(x0: 3, x1: 512, x2: 1200, x3: 0, x4: 0, x5: 0, x8: 3)
        precondition(fs.call(read) == .error(35) && fs.shouldBlock(read))
        precondition(call(593, 4, cwd, path("/tmp"), 256) == .error(9))
        precondition(call(593, 0, cwd, 1, 256) == .error(22))
        for invalid in [UInt64(0), 0x3000_0100, 0x4000_0100, 0x8000] {
            precondition(call(593, 3, cwd, 1, invalid) == .error(22))
        }
        precondition(call(593, 3, cwd, path("/etc"), 256) == .error(45))
        precondition(call(593, 3, cwd, path("/tmp/missing"), 256) == .error(2))
        precondition(call(593, 3, cwd, path("/tmp"), 0x8000_0100) == .value(1))
        precondition(call(5, path("/tmp/name"), 0xa02, 0o600) == .value(4))
        precondition(call(593, 3, cwd, 1, 2, uid: 1000) == .error(13))
        precondition(call(593, 3, cwd, 1, 0x0100_0002) == .error(20))
        precondition(call(594, 3, 1) == .error(22)) // one-shot watch retired
        precondition(fs.readiness(3, 5) == 1 && Filesystem.takeNotificationWake())
        precondition(!Filesystem.takeNotificationWake())
        precondition(call(3, 3, 8190, 99) == .error(14)) // copyout failure leaves the queue intact
        precondition(call(3, 3, 512, 23) == .error(22))
        precondition(call(3, 3, 512, 39) == .value(24))
        precondition(word(512, 4) == 1 && word(516, 4) == 256 && word(524, 4) == 8)
        precondition(UserSpace.text(528) == "name" && word(532, 4) == 0)
        precondition(call(3, 3, 512, 16) == .value(16) && word(516, 4) == 0x8000)
        precondition(call(593, 3, cwd, 1, 6) == .value(2))
        precondition(call(4, 4, 512, 1) == .value(1))
        precondition(call(4, 4, 512, 1) == .value(1)) // same event coalesces
        precondition(call(123, 4, 0o644) == .value(0))
        precondition(fs.call(read) == .value(32))
        precondition(word(516, 4) == 2 && word(532, 4) == 4)
        precondition(call(6, 4) == .value(0) && call(10, 1) == .value(0))
        precondition(fs.call(read) == .value(32) && word(532, 4) == 0x8000)

        // A duplicated descriptor retains its queue after the original closes.
        precondition(call(41, 3) == .value(4) && call(6, 3) == .value(0))
        precondition(call(593, 4, cwd, path("/tmp"), 0x300) == .value(3))
        for _ in 0..<18 {
            precondition(call(136, path("/tmp/d"), 0o700) == .value(0))
            precondition(call(137, 1) == .value(0))
        }
        precondition(call(3, 4, 512, 1200) == .value(32 * 20 + 16))
        precondition(word(516, 4) == 0x4000_0100 && word(536, 4) == 0x4000_0200)
        precondition(word(1152, 4) == 0xffff_ffff && word(1156, 4) == 0x4000)
        precondition(fs.readiness(4, 5) == 0 && call(6, 4) == .value(0))
        UserSpace.memory[400] = 4
        for _ in 0..<20 {
            precondition(call(577, 2, 400, 4) == .value(3))
            precondition(fs.call(read) == .error(35) && !fs.shouldBlock(read))
            precondition(call(6, 3) == .value(0))
        }
    }

    static func timerDescriptors() {
        var fs = Filesystem()
        let saved = SystemInfo.monotonicTicks
        defer { SystemInfo.monotonicTicks = saved; fs.onExit() }
        func frame(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0, _ d: UInt64 = 0) -> UserFrame {
            .init(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: n)
        }
        func spec(_ period: UInt64, _ seconds: UInt64, _ nanos: UInt64) {
            precondition(UserSpace.write(256, 32) { data in
                data.put(0, 0); data.put(8, period); data.put(16, seconds); data.put(24, nanos)
            })
        }
        let read = frame(3, 3, 512, 8)
        precondition(fs.call(frame(585, 4)) == .value(3))
        // 143 expirations in one microsecond. Keep the original 7 ns
        // phase even though the clock advances in 1000 ns steps.
        spec(7, 0, 5)
        precondition(fs.call(frame(587, 3, 0, 256)) == .value(0))
        precondition(fs.readiness(3, 5) == 0 && fs.pollTimer == 1)
        SystemInfo.monotonicTicks += 1
        precondition(fs.call(read) == .value(8) && UserSpace.word(512) == 143)
        precondition(fs.call(frame(586, 3, 512)) == .value(0))
        precondition(UserSpace.word(520) == 7 && UserSpace.word(536) == 6)
        spec(0, UInt64(Int64.max), 999999999)
        precondition(fs.call(frame(587, 3, 1, 256)) == .value(0))
        fs.pollTimer = nil
        precondition(fs.readiness(3, 1) == 0 && fs.pollTimer == UInt64.max)
        precondition(fs.call(frame(586, 3, 512)) == .value(0) && UserSpace.word(528) == UInt64(Int64.max))
        // A failed old-value copyout still arms the new timer. Hold its
        // description while another thread closes and reuses descriptor 3.
        spec(0, 0, 5000000)
        precondition(fs.call(frame(587, 3, 0, 256, .max)) == .error(14))
        var deadline: UInt64?, timer: Int?
        precondition(fs.waitForIO(read, held: &timer, deadline: &deadline) && deadline == 5000)
        guard let held = timer else { preconditionFailure() }
        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(fs.call(frame(585, 5, 0x100004)) == .value(3))
        SystemInfo.monotonicTicks += 5000
        precondition(fs.resumeIO(held, read, uid: 0, pid: 1) == .value(8) && UserSpace.word(512) == 1)
        Filesystem.releaseIO(held)
        precondition(fs.call(read) == .error(35))
        fs.onExec()
        precondition(fs.call(read) == .error(9))
        precondition(fs.call(frame(585, 0, 4)) == .value(3))
        let old = FileTime.now!
        let future = old.plus(FileTime(seconds: 60))
        spec(0, future.seconds, future.nanos)
        precondition(fs.call(frame(587, 3, 3, 256)) == .value(0))
        Filesystem.clockChanged(from: old, to: future)
        precondition(fs.call(read) == .error(85) && fs.call(read) == .error(35))
        precondition(fs.call(frame(587, 3, 1, 256)) == .value(0))
        Filesystem.clockChanged(from: old, to: FileTime())
        precondition(fs.call(read) == .value(0) && fs.call(read) == .error(35))
    }

    static func sysvSemaphores() {
        var bank = SysVSemaphores()
        func call(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, retry: Bool = false) -> ResultCode? {
            bank.call(.init(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: n),
                      pid: 1, tid: 100001, uid: 1000, groups: GroupSet(1000), retry: retry)
        }
        func op(_ number: UInt64, _ change: Int16, _ flags: UInt64 = 0) {
            precondition(UserSpace.write(512, 6) { bytes in
                bytes.put(0, number, width: 2)
                bytes.put(2, UInt64(UInt16(bitPattern: change)), width: 2)
                bytes.put(4, flags, width: 2)
            })
        }
        guard case .value(let first) = call(221, 0, 1, 0o600),
              case .value(let id) = call(221, 0, 2, 0o600) else { preconditionFailure() }
        // Neither moving the set nor overwriting the caller's vector during
        // a wait may redirect the original request.
        op(1, -1)
        precondition(call(222, id, 512, 1) == nil)
        op(99, -1)
        precondition(call(510, first) == .value(0))
        precondition(UserSpace.write(256, 8) { $0.put(0, 1) })
        precondition(call(510, id, 1, 8, 256) == .value(0))
        precondition(call(222, id, 512, 1, retry: true) == .value(0))
        precondition(call(510, id, 1, 5) == .value(0))
        op(1, -1)
        precondition(call(222, id, 512, 1) == nil)
        bank.cancel(100001)
        precondition(call(510, id, 1, 3) == .value(0))
        precondition(call(222, id, 512, 1) == nil)
        precondition(call(510, id) == .value(0))
        guard case .value = call(221, 0, 1, 0o600),
              case .value(let next) = call(221, 0, 339, 0o600) else { preconditionFailure() }
        precondition(call(222, id, 512, 1, retry: true) == .error(82)) // EIDRM after slot reuse
        precondition(call(221, 0, 1) == .error(28))
        precondition(call(221, 0, 341) == .error(22))
        precondition(call(222, next, 512, .max) == .error(7))
        op(338, 16385, 0o10000)
        precondition(call(222, next, 512, 1) == .error(34))
        precondition(call(510, next, 338, 5) == .value(0))
        op(338, 2, 0o10000)
        precondition(call(222, next, 512, 1) == .value(0))
        precondition(call(510, next, 338, 8, 256) == .value(0))
        bank.exit(1)
        precondition(call(510, next, 338, 5) == .value(1)) // SETVAL cleared the undo
    }

    static func semaphores() {
        var fs = Filesystem()
        defer { fs.onExit() }
        func frame(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> UserFrame {
            .init(x0: a, x1: b, x2: c, x3: 0o600, x4: 0, x5: 0, x8: n)
        }
        func call(_ request: UserFrame, uid: UInt64 = 1000) -> ResultCode {
            guard case .done(let result) = fs.semaphore(request, uid: uid) else { preconditionFailure() }
            return result
        }
        func name(_ index: Int) -> UInt64 {
            let bytes = Array("/slot-\(index)".utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return 1
        }
        let create = frame(404, 256)
        precondition(call(create) == .value(0) && UserSpace.word(256) == 3)
        precondition(fs.call(frame(41, 3)) == .value(4))
        guard case .block(let held) = fs.semaphore(frame(402, 3), uid: 1000) else { preconditionFailure() }
        precondition(call(frame(408, 4)) == .error(16)) // EBUSY
        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(call(create) == .value(0) && UserSpace.word(256) == 3)
        precondition(call(frame(401, 3)) == .value(0)) // new descriptor, no waiter
        guard case .posted(let target) = fs.semaphore(frame(401, 4), uid: 1000) else { preconditionFailure() }
        precondition(held == target)
        Filesystem.finishSemaphoreWait(held, acquired: true)
        precondition(call(frame(403, 4)) == .error(35) && call(frame(403, 3)) == .value(0))
        fs.onExec() // dup did not inherit FD_CLOEXEC
        precondition(call(frame(408, 3)) == .error(22) && call(frame(408, 4)) == .value(0))

        // A wait alone pins an unlinked object, even after the last close.
        precondition(call(frame(405, 256, name(0), 0xa00)) == .value(0))
        precondition(call(frame(405, 256, name(0)), uid: 1001) == .error(1))
        precondition(call(frame(406, name(0)), uid: 1001) == .error(1))
        guard case .block(let pending) = fs.semaphore(frame(402, 3), uid: 1000) else { preconditionFailure() }
        precondition(call(frame(406, name(0))) == .value(0) && call(frame(400, 3)) == .value(0))
        for i in 0..<29 {
            precondition(call(frame(405, 256, name(i), 0xa00)) == .value(0))
            precondition(call(frame(400, 3)) == .value(0))
        }
        precondition(call(create) == .error(28))
        precondition(call(frame(405, 256, name(29), 0xa00)) == .error(23))
        Filesystem.finishSemaphoreWait(pending, acquired: false)
        precondition(call(create) == .value(0) && call(frame(408, 3)) == .value(0))
        for i in 0..<29 { precondition(call(frame(406, name(i))) == .value(0)) }
    }

    static func advisoryLocks() {
        var fs = Filesystem()
        defer { fs.onExit() }
        func frame(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> UserFrame {
            .init(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: number)
        }
        func lock(_ fd: UInt64, _ how: UInt64) -> ResultCode? { fs.call(frame(131, fd, how)) }
        let path = Array("/tmp/locks".utf8) + [0]
        UserSpace.memory.replaceSubrange(1...path.count, with: path)
        precondition(fs.call(frame(5, 1, 0x216, 0o600)) == .value(3)) // O_SHLOCK | O_NONBLOCK
        precondition(fs.call(frame(5, 1, 0x10)) == .value(4))
        precondition(lock(3, 0) == .error(9) && lock(0, 1) == .error(45))
        precondition(lock(3, 6) == .error(35) && !fs.shouldBlock(frame(131, 3, 6)))
        // A failed nonblocking upgrade keeps the shared lock. Sleeping for
        // an upgrade drops it and uses LOCK_NB, independent of O_NONBLOCK.
        precondition(lock(4, 6) == .error(35))
        precondition(lock(3, 2) == .error(35) && fs.shouldBlock(frame(131, 3, 2)))
        precondition(lock(4, 6) == .value(0))
        let attempt = frame(499, 0xffff_ff9c, 1, 0x20)
        precondition(fs.call(attempt) == .error(35) && fs.shouldBlock(attempt))
        precondition(!fs.shouldBlock(frame(5, 1, 0x14)))
        precondition(fs.call(frame(41, 4)) == .value(5))
        var child = fs
        child.onFork()
        precondition(child.call(frame(131, 5, 8)) == .value(0))
        precondition(lock(3, 6) == .value(0))
        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(lock(4, 5) == .error(35))
        child.onExit()
        precondition(lock(5, 6) == .value(0))
        precondition(fs.call(frame(6, 5)) == .value(0))
        precondition(fs.call(frame(5, 1, 0x14)) == .error(35))
        precondition(fs.call(frame(6, 4)) == .value(0))
        precondition(fs.call(frame(5, 1, 0x100020)) == .value(3)) // O_CLOEXEC | O_EXLOCK
        fs.onExec()
        precondition(fs.call(attempt) == .value(3))
        // Reusing a name after unlink must not inherit the old inode's lock.
        precondition(fs.call(frame(10, 1)) == .value(0))
        precondition(fs.call(frame(5, 1, 0x226, 0o600)) == .value(4))
        precondition(fs.call(frame(10, 1)) == .value(0))
    }

    static func copyRange() {
        var fs = Filesystem()
        defer { fs.onExit() }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, _ e: UInt64 = 0, _ f: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: e, x5: f, x8: number))
        }
        func path(_ name: String) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return 1
        }
        func word(_ offset: Int, _ value: UInt64) {
            for i in 0..<8 { UserSpace.memory[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        precondition(call(5, path("/etc/motd")) == .value(3))
        precondition(call(5, path("/tmp/dst"), 0xa02, 0o600) == .value(4))
        precondition(call(41, 4) == .value(5))
        precondition(call(569, 3, 0, 3, 0, 1) == .error(9))
        precondition(call(569, 3, 8190, 4, 0, 1) == .error(14))
        precondition(call(569, 3, 0, 4, 8190, 1) == .error(14))
        precondition(call(569, 3, 0, 4, 0, 1, 1) == .error(22))
        precondition(call(569, 3, 0, 4, 0, 1, 0x0080_0000) == .error(45))
        precondition(call(569, 4, 0, 5, 0, 1) == .error(22))
        word(128, 0)
        word(136, 65532)
        // Length is size_t. Clamp to both EOF and destination space.
        precondition(call(569, 3, 128, 4, 136, .max) == .value(4))
        precondition(UserSpace.word(128) == 4 && UserSpace.word(136) == 65536)
        precondition(call(569, 3, 128, 4, 136, 1) == .error(27))
        precondition(call(478, 3, 0, 1) == .value(0) && call(478, 4, 0, 1) == .value(0))
        precondition(call(475, 4, 512, 6, 65530) == .value(6))
        precondition(UserSpace.word(512, 6) == 0x636c65570000) // zero hole and "Welc"
        // Disjoint ranges on the same vnode, including a multi-page copy.
        word(128, 57344)
        precondition(call(569, 4, 128, 5, 0, 8192) == .value(8192))
        precondition(UserSpace.word(128) == 65536 && call(478, 4, 0, 1) == .value(8192))
        precondition(call(475, 4, 512, 4, 8188) == .value(4))
        precondition(UserSpace.word(512, 4) == 0x636c6557)
        word(128, .max)
        precondition(call(569, 3, 128, 4, 0, 1) == .error(22))
        precondition(call(569, 3, 128, 4, 0, 0) == .value(0))
        word(128, UInt64(Int.max))
        precondition(call(569, 3, 128, 4, 0, .max) == .value(0))
        precondition(call(10, path("/tmp/dst")) == .value(0))
    }

    static func fileOperations() {
        var fs = Filesystem()
        defer { fs.onExit() }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, _ e: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: e, x5: 0, x8: number))
        }
        func put(_ at: Int, _ value: UInt64) {
            for i in 0..<8 { UserSpace.memory[at + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
        }
        let word = UserSpace.word
        let path = Array("/tmp/vec".utf8) + [0]
        UserSpace.memory.replaceSubrange(1...path.count, with: path)
        precondition(call(5, 1, 0xa02, 0o600) == .value(3))
        precondition(call(5, 1, 0) == .value(4) && call(10, 1) == .value(0))
        // POSIX file calls return the error number without setting carry.
        precondition(call(530, 3, 8, 0) == .value(22))
        precondition(call(530, 3, UInt64(Int.max), 1) == .value(27))
        precondition(call(530, 4, 0, 1) == .value(9))
        precondition(call(531, 99, 0, 0, 0) == .value(9))
        precondition(call(531, 3, 0, 1, 6) == .value(22))
        precondition(call(531, 3, UInt64(Int.max), 1, 0) == .value(22))
        for advice in UInt64(0)...5 {
            precondition(call(531, 4, 0, 0, advice) == .value(0))
        }
        precondition(call(530, 3, 10, 6) == .value(0))
        precondition(call(550, 3) == .value(0) && call(550, 99) == .error(9))
        precondition(call(478, 3, 2) == .value(2))
        put(128, 320); put(136, 4); put(144, 352); put(152, 4)
        put(320, 0x04030201); put(352, 0x08070605)
        precondition(call(290, 3, 128, 2, 4) == .value(8))
        precondition(call(290, 4, 128, 2, 0) == .error(9))
        precondition(call(290, 3, 128, 2, .max) == .error(22))
        precondition(call(289, 3, 8191, 1, 0) == .error(14))
        precondition(call(289, 3, 128, 1025, 0) == .error(22))
        precondition(call(289, 3, 0, 0, 0) == .value(0))
        precondition(call(530, 3, 0, 3) == .value(0))
        // Reject aggregate overflow before modifying even the first vector.
        put(152, UInt64(Int.max))
        precondition(call(290, 3, 128, 2, 0) == .error(22))
        precondition(call(475, 3, 432, 4, 0) == .value(4) && word(432, 4) == 0)
        // First output overwrites the second iovec. The kernel must have
        // snapshotted its original base and length before either copyout.
        put(128, 144); put(144, 432); put(152, 4)
        precondition(call(289, 3, 128, 2, 4) == .value(8))
        precondition(word(144, 4) == 0x04030201 && word(432, 4) == 0x08070605)
        precondition(call(478, 3, 0, 1) == .value(2))
        put(128, 440); put(144, 448)
        precondition(call(120, 4, 128, 2) == .value(8) && word(448, 4) == 0x04030201)
        precondition(call(478, 4, 0, 1) == .value(8))
        precondition(call(289, 4, 128, 2, 15) == .value(1))
        put(512, 5); put(520, 6)
        precondition(call(580, 3, 2, 512, 0, 544) == .error(22))
        precondition(word(544, 8) == 5 && word(552, 8) == 6)
        precondition(call(580, 4, 1, 512) == .error(9))
        precondition(call(580, 3, 1, 8191) == .error(14))
        precondition(call(580, 3, 1, 512, 0, 544) == .value(0))
        precondition(word(544, 8) == 11 && word(552, 8) == 0)
        precondition(call(475, 4, 600, 8, 4) == .value(8) && word(600, 8) == 0x0800000000000001)
        precondition(call(478, 3, 0, 2) == .value(16))
        precondition(call(542, 672) == .value(0))
        precondition(call(289, 5, 128, 2, 0) == .error(29))
        precondition(call(290, 6, 128, 2, 0) == .error(29))
        precondition(call(530, 6, 0, 1) == .value(29))
        precondition(call(531, 5, 0, 0) == .value(29))
        precondition(call(550, 6) == .error(22))
    }

    static func timestamps() {
        var fs = Filesystem()
        defer { fs.onExit() }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  uid: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: number), uid: uid)
        }
        let path = Array("/tmp/stamp".utf8) + [0]
        UserSpace.memory.replaceSubrange(1...path.count, with: path)
        func word(_ offset: Int) -> UInt64 { UserSpace.word(offset) }
        precondition(call(5, 1, 0xa02, 0o600) == .value(3))
        precondition(call(551, 3, 4000) == .value(0))
        precondition(word(4096) == 1_700_000_000 && word(4104) == 123_456_000)
        precondition(call(546, 999, 8190) == .error(14)) // copyin precedes fd lookup
        precondition(call(546, 3, uid: 1000) == .error(13))
        precondition(call(124, 3, 0o666) == .value(0))
        UserSpace.memory.replaceSubrange(5000..<5032, with: repeatElement(0, count: 32))
        UserSpace.memory[5000] = 10
        UserSpace.memory[5016] = 20
        precondition(call(546, 3, 5000, uid: 1000) == .error(1))
        precondition(call(546, 3, 5000) == .value(0))
        precondition(call(551, 3, 4000) == .value(0) && word(4048) == 10 && word(4064) == 20)
        UserSpace.memory.replaceSubrange(5008..<5016, with: repeatElement(255, count: 8))
        precondition(call(546, 3, 5000, uid: 1000) == .error(1))
        UserSpace.memory.replaceSubrange(5024..<5032, with: repeatElement(255, count: 8))
        precondition(call(546, 3, 5000, uid: 1000) == .value(0))
        precondition(call(551, 3, 4000) == .value(0) && word(4048) == 1_700_000_000 && word(4096) == 20)
        precondition(call(10, 1) == .value(0))
    }

    static func localSockets() {
        var fs = Filesystem()
        defer { fs.onExit() }
        fs.groups = GroupSet(42)
        let word = UserSpace.word
        func frame(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                   _ d: UInt64 = 0, _ e: UInt64 = 0) -> UserFrame {
            .init(x0: a, x1: b, x2: c, x3: d, x4: e, x5: 0, x8: number)
        }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, _ e: UInt64 = 0) -> ResultCode? {
            fs.call(frame(number, a, b, c, d, e), uid: 501)
        }
        func readiness(_ fd: UInt8) -> UInt64 {
            UserSpace.memory.replaceSubrange(2500..<2508, with: [fd, 0, 0, 0, 0x45, 0x40, 0xff, 0xff])
            let result = call(209, 2500, 1)
            let ready = word(2506, 2)
            precondition(result == .value(ready == 0 ? 0 : 1))
            return ready
        }

        precondition(call(135, 0, 1, 0, 3000) == .error(47)) // EAFNOSUPPORT
        precondition(call(135, 2, 1, 0, 3000) == .error(45)) // EOPNOTSUPP
        precondition(call(135, 28, 2, 0, 3000) == .error(45))
        precondition(call(135, 2, 1, 17, 3000) == .error(43))
        precondition(call(135, 1, 0, 0, 3000) == .error(43))
        precondition(call(135, 1, 3, 0, 3000) == .error(41))
        for _ in 0..<8 { precondition(call(135, 1, 2, 0, 8190) == .error(14)) }
        precondition(call(135, 1, 0x7000_0002, 6, 3000) == .value(0))
        precondition(word(3000, 4) == 3 && word(3004, 4) == 4)
        for fd: UInt64 in [3, 4] {
            precondition(call(92, fd, 1) == .value(5) && call(92, fd, 3) == .value(6))
        }
        precondition(call(4, 3, 1, 0) == .value(0) && readiness(4) == 0x45)
        precondition(call(3, 4, 1, 1) == .value(0) && readiness(4) == 4)
        precondition(call(575, 3, .max) == .value(0))
        precondition(call(135, 1, 0x8000_0001, 0, 3000) == .error(41))
        for _ in 0..<8 { precondition(call(135, 1, 1, 0, 8190) == .error(14)) }
        fs.descriptorLimit = 4
        precondition(call(135, 1, 1, 0, 3000) == .error(24))
        fs.descriptorLimit = 19
        precondition(call(29, 3, 1, 1) == .error(9))
        precondition(call(133, 1, 1, 1) == .error(38))
        precondition(call(542, 3000) == .value(0))
        precondition(call(29, 3, 1, 1) == .error(38) && call(134, 4, 1) == .error(38))
        precondition(call(575, 3, .max) == .value(0))

        // SOCK_CLOEXEC, SOCK_CLOFORK and SOCK_NONBLOCK use different
        // bits from the corresponding open(2) flags.
        precondition(call(135, 1, 0x7000_0001, 0, 3000) == .value(0))
        precondition(word(3000, 4) == 3 && word(3004, 4) == 4)
        for fd: UInt64 in [3, 4] {
            precondition(call(92, fd, 1) == .value(5) && call(92, fd, 3) == .value(6))
        }
        precondition(call(29, 3, 1, 1) == .error(35) && !fs.shouldBlock(frame(29, 3)))
        precondition(call(41, 4) == .value(5) && call(92, 5, 1) == .value(0))
        precondition(call(92, 5, 4, 2) == .value(0) && call(92, 4, 3) == .value(2))
        var child = fs
        child.onFork()
        precondition(child.call(frame(3, 3, 1, 1)) == .error(9))
        precondition(child.call(frame(3, 4, 1, 1)) == .error(9))
        precondition(child.call(frame(3, 5, 1, 1)) == .error(35))
        precondition(call(6, 5) == .value(0) && call(6, 4) == .value(0))
        precondition(readiness(3) == 4)
        UserSpace.memory.replaceSubrange(1...4, with: [1, 2, 3, 4])
        precondition(child.call(frame(133, 5, 1, 4)) == .value(4))
        precondition(readiness(3) == 0x45)
        precondition(call(551, 3, 4000) == .value(0))
        precondition(word(4000, 8) == .max && word(4016, 8) == 0 && word(4024, 2) == 0o140666)
        precondition(word(4028, 4) == 501 && word(4032, 4) == 42)
        precondition(word(4112, 8) == 4 && word(4120, 8) == 0 && word(4128, 4) == 16384)
        precondition(fs.mountID(descriptor: 3) == .error(9) && call(478, 3) == .error(29))
        precondition(call(29, 3, 3000, 3, 2) == .value(3) && word(3000, 3) == 0x030201)
        precondition(call(54, 3, 0x4004667f, 3000) == .value(0) && word(3000, 4) == 4)
        child.onExit()
        precondition(readiness(3) == 0x4051)
        precondition(call(3, 3, 3000, 4) == .value(4) && word(3000, 4) == 0x04030201)
        precondition(call(29, 3, 3000, 4) == .value(0))
        precondition(call(133, 3, 1, 4) == .error(32) && call(134, 3, 1) == .error(57))
        fs.onExec()
        precondition(call(551, 3, 4000) == .error(9))

        precondition(call(135, 1, 1, 0, 3000) == .value(0))
        precondition(call(29, 3, 1, 1) == .error(35) && fs.shouldBlock(frame(29, 3)))
        precondition(call(29, 3, 1, 1, 0x80) == .error(35) && !fs.shouldBlock(frame(29, 3, 1, 1, 0x80)))
        precondition(call(133, 4, 1, 1, 1) == .error(45))
        precondition(call(133, 4, 1, 1, 0, 100) == .error(45))
        precondition(call(29, 3, 1, 1, 0, 100) == .error(45))
        precondition(call(27, 3) == .error(45) && call(28, 4) == .error(45))
        precondition(call(105, 3) == .error(42) && call(118, 4) == .error(42))
        precondition(call(134, 4, 3) == .error(22) && readiness(3) == 4)
        for _ in 0..<4 { precondition(call(4, 4, 1, 4096) == .value(4096)) }
        precondition(call(133, 4, 1, 1) == .error(35) && fs.shouldBlock(frame(133, 4)))
        precondition(call(133, 4, 1, 1, 0x80) == .error(35) && !fs.shouldBlock(frame(133, 4, 1, 1, 0x80)))
        precondition(readiness(4) == 0 && call(3, 3, 1000, 1) == .value(1))
        precondition(readiness(4) == 4 && call(133, 4, 1, 2) == .value(1))
        precondition(call(134, 4, 1) == .value(0)) // SHUT_WR
        precondition(readiness(3) == 0x4045 && readiness(4) == 0x10)
        precondition(call(4, 4, 1, 1) == .error(32) && call(3, 3, 1000, 2) == .value(2))
        precondition(call(4, 3, 1, 4) == .value(4) && call(29, 4, 3000, 4) == .value(4))
        precondition(call(134, 3, 0) == .value(0) && call(3, 3, 1, 1) == .value(0))
        precondition(call(575, 3, .max) == .value(0))
        for _ in 0..<4 { precondition(call(135, 1, 1, 0, 3000) == .value(0)) }
        precondition(call(135, 1, 1, 0, 3000) == .error(55))
        precondition(call(542, 3000) == .error(23))
    }

    static func pathCalls() {
        var fs = Filesystem()
        defer { fs.onExit() }
        func path(_ name: String, at: Int = 1) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(at..<(at + bytes.count), with: bytes)
            return UInt64(at)
        }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, _ e: UInt64 = 0, uid: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: e, x5: 0, x8: number), uid: uid)
        }
        let text = UserSpace.text
        precondition(call(5, path("/tmp"), 0x20000) == .value(3))
        precondition(call(496, 3, path("pathdir"), 0o700) == .value(0))
        precondition(call(499, 3, path("pathdir"), 0x20000) == .value(4))
        precondition(call(499, 4, path("leaf"), 0xa02, 0o600) == .value(5))
        precondition(call(499, 3, path("other"), 0xa02, 0o600) == .value(6))
        precondition(call(574, 4, path("leaf"), 512, 1) == .error(22))
        precondition(call(574, 4, path("leaf"), 512, 2) == .error(12))
        precondition(call(574, 4, path("leaf"), 8191, 1024) == .error(14))
        precondition(call(574, 4, path("leaf"), 512, 1024, 1) == .error(22))
        precondition(call(574, 4, path("leaf"), 512, 1024, uid: 1234) == .error(13))
        precondition(call(574, 4, path("./../pathdir//leaf"), 1, 1024) == .value(0))
        precondition(text(1) == "/tmp/pathdir/leaf")
        precondition(call(574, 99, path("/"), 512, 2) == .value(0) && text(512) == "/")
        precondition(call(574, 99, path("leaf"), 512, 1024) == .error(9))
        precondition(call(574, 5, path("leaf"), 512, 1024) == .error(20))
        precondition(call(574, 3, path("absent"), 512, 1024) == .error(2))
        precondition(call(568, 3, path("other"), 99) == .error(9))
        precondition(call(568, 3, path("other"), 6, 0x400) == .error(22))
        precondition(call(568, 3, path("other"), 6, 0x800) == .error(20))
        precondition(call(568, 4, path("../other"), 6, 0x2000) == .error(93))
        precondition(call(568, 3, path("pathdir"), 4, 0x800) == .error(66))

        func swap(_ d1: UInt64, _ a: String, _ d2: UInt64, _ b: String,
                  flags: UInt64 = 2) -> ResultCode? {
            call(602, d1, path(a), d2, path(b, at: 200), flags)
        }
        precondition(swap(3, "other", 4, "leaf", flags: 3) == .error(22))
        precondition(swap(3, "other", 4, "leaf", flags: 1) == .error(17))
        precondition(swap(3, "other", 3, "other", flags: 1) == .error(17))
        precondition(swap(3, "other", 3, "absent") == .error(2))
        precondition(swap(3, "pathdir", 4, "leaf") == .error(22))
        precondition(swap(4, "leaf", 3, "pathdir") == .error(22))
        // A nonempty directory and a regular file may be exchanged.
        precondition(swap(3, "pathdir", 3, "other") == .value(0))
        precondition(call(574, 4, path("leaf"), 512, 1024) == .value(0))
        precondition(text(512) == "/tmp/other/leaf")
        precondition(swap(4, "leaf", 3, "pathdir") == .value(0))
        precondition(call(568, 4, path("leaf"), 5) == .error(11))
        precondition(call(568, 4, path("leaf"), 6, 0x2000) == .value(0))
        precondition(call(568, 3, path("pathdir"), 5) == .value(0))
        precondition(call(568, 3, path("other"), 4, 0x800) == .value(0))
    }

    static func rootChanges() {
        func call(_ fs: inout Filesystem, _ n: UInt64, _ name: String, _ b: UInt64 = 0) -> ResultCode? {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return fs.call(.init(x0: 1, x1: b, x2: 0, x3: 0, x4: 0, x5: 0, x8: n))
        }
        var parent = Filesystem()
        defer { parent.onExit() }
        var child = parent
        child.onFork()
        precondition(call(&child, 61, "/usr") == .value(0))
        precondition(call(&child, 12, "/bin") == .value(0))
        precondition(child.call(.init(x0: 512, x1: 64, x2: 0, x3: 0, x4: 0, x5: 0, x8: 326)) == .value(0))
        precondition(UserSpace.text(512) == "/bin")
        for name in ["/bin/sh", "/libexec/ld-elf.so.1"] {
            let global = Filesystem.Interpreter(name.utf8Span.span, in: parent, uid: 0)
            let local = Filesystem.Interpreter(name.utf8Span.span, in: child, uid: 0)
            guard case .value(true) = global.contents({ !$0.isEmpty }),
                  case .error(2) = local.contents({ !$0.isEmpty }) else { preconditionFailure() }
        }
        child.onExit()

        // A detached root cannot be recycled underneath an inherited
        // namespace. Repetition also checks that exit releases both pins.
        for _ in 0..<40 {
            precondition(call(&parent, 136, "/tmp/held", 0o755) == .value(0))
            child = parent
            child.onFork(empty: true)
            precondition(call(&child, 61, "/tmp/held") == .value(0))
            precondition(call(&child, 137, "///") == .error(21))
            precondition(call(&child, 10, "/") == .error(21))
            var peer = child
            peer.onFork()
            child.onExit()
            peer.onExec()
            precondition(call(&parent, 137, "/tmp/held") == .value(0))
            precondition(call(&parent, 136, "/tmp/held", 0o755) == .value(0))
            precondition(call(&parent, 136, "/tmp/held/fresh", 0o755) == .value(0))
            precondition(call(&peer, 33, "/fresh") == .error(2))
            peer.onExit()
            precondition(call(&parent, 137, "/tmp/held/fresh") == .value(0))
            precondition(call(&parent, 137, "/tmp/held") == .value(0))
        }
    }

    static func namedPipes() {
        var fs = Filesystem(), peer = Filesystem()
        func path(_ name: String = "/tmp/named-pipe") -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return 1
        }
        func frame(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> UserFrame {
            UserFrame(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: n)
        }
        let device = frame(559, 0xffff_ff9c, path(), 0o020600)
        precondition(fs.call(device, uid: 17) == .error(1))
        precondition(fs.call(device) == .value(0))
        precondition(fs.call(device) == .error(17))
        precondition(fs.call(frame(5, path())) == .error(45))
        precondition(fs.call(frame(10, path())) == .value(0))
        precondition(fs.call(frame(5, path())) == .error(2))
        precondition(fs.call(frame(132, path(), 0o600)) == .value(0))
        precondition(fs.call(frame(5, path(), 4), uid: 17) == .error(13))
        for _ in 0..<16 {
            precondition(fs.call(frame(5, path(), 1), mayYield: true) == .error(35))
            Filesystem.cancelFIFO(fs.waitingFIFO!)
            fs.waitingFIFO = nil
        }

        // Wake a pending open after the inode has lost its last name.
        let opening = frame(5, path())
        precondition(fs.call(opening, mayYield: true) == .error(35))
        precondition(peer.call(frame(5, path(), 5)) == .value(3))
        precondition(peer.call(frame(503, 0xffff_ff9c, path())) == .value(0))
        precondition(peer.call(frame(132, path(), 0o600)) == .value(0))
        precondition(peer.call(frame(5, path(), 5)) == .error(6))
        precondition(fs.call(opening, mayYield: true) == .value(3))

        // A second thread reuses the fd while read sleeps. Only the retry
        // should see the FIFO, subsequent calls use the new description.
        let read = frame(3, 3, 301, 1)
        precondition(fs.call(read, mayYield: true) == .error(35))
        let hold = fs.waitingFIFO
        fs.waitingFIFO = nil
        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(fs.call(frame(5, path("/dev/null"))) == .value(3))
        UserSpace.memory[300] = 42
        precondition(peer.call(frame(4, 3, 300, 1)) == .value(1))
        precondition(peer.call(frame(6, 3)) == .value(0))
        fs.waitingFIFO = hold
        precondition(fs.call(read, mayYield: true) == .value(1) && UserSpace.memory[301] == 42)
        precondition(fs.call(read) == .value(0))
        precondition(peer.call(frame(503, 0xffff_ff9c, path())) == .value(0))
        fs.onExit()
        peer.onExit()
    }

    static func temporaryDirectories() {
        var fs = Filesystem()
        var user: UInt64 = 1000
        func path(_ name: String, at: Int = 1) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(at..<(at + bytes.count), with: bytes)
            return UInt64(at)
        }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0,
                  _ c: UInt64 = 0, _ d: UInt64 = 0) -> ResultCode? {
            fs.groups = GroupSet(user)
            return fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: number), uid: user)
        }
        let atcwd: UInt64 = 0xffff_ff9c
        let word = UserSpace.word
        let text = UserSpace.text

        // Directory ownership, traversal and relative *at operations.
        precondition(call(136, path("/etc/new"), 0o777) == .error(30))
        precondition(call(136, path("/tmp/a/"), 0o777) == .value(0))
        precondition(call(136, path("/tmp/a"), 0o700) == .error(17))
        precondition(call(5, path("/tmp/a"), 0x20000) == .value(3))
        precondition(call(551, 3, 4000) == .value(0))
        precondition(word(4024, 2) == 0o40755 && word(4028, 4) == 1000 && word(4016, 8) == 2)
        let firstInode = word(4008, 8)
        precondition(call(496, 3, path("b"), 0o700) == .value(0))
        precondition(call(551, 3, 4000) == .value(0) && word(4016, 8) == 3)
        precondition(call(499, 3, path("b"), 0x20000) == .value(4))
        precondition(call(13, 4) == .value(0))
        precondition(call(326, 3000, 8) == .error(34) && call(326, 3000, 9) == .value(0))
        precondition(text(3000) == "/tmp/a/b")
        precondition(call(5, path("data"), 0x202, 0o600) == .value(5))
        precondition(call(3, 4, 3000, 1) == .error(21))
        precondition(call(554, 4, 3000, 4096) == .value(96))
        precondition(text(3056) == ".." && word(3032, 8) == firstInode && text(3088) == "data")
        precondition(call(137, path(".")) == .error(22) && call(137, path("data")) == .error(20))
        precondition(call(503, 3, path("b"), 0x800) == .error(66))
        precondition(call(10, path("/tmp/a/b")) == .error(1))
        precondition(call(128, path("/tmp/a"), path("cycle", at: 200)) == .error(22))
        precondition(call(501, 3, path("b"), 3, path("renamed", at: 200)) == .value(0))
        precondition(call(326, 3000, 1024) == .value(0) && text(3000) == "/tmp/a/renamed")

        // No search permission means even known filenames are inaccessible.
        user = 2000
        precondition(call(33, path("/tmp/a/renamed/data")) == .error(13))
        precondition(call(499, 4, path("data")) == .error(13))
        precondition(call(13, 4) == .error(13))
        precondition(call(496, 3, path("forbidden"), 0o777) == .error(13))
        precondition(call(15, path("/tmp/a"), 0o777) == .error(1))
        precondition(call(124, 3, 0o777) == .error(1))
        expectExecError(fs, path("/tmp/a/renamed/../../../bin/sh"), 13, uid: user)
        precondition(call(137, path("/tmp/a")) == .error(1)) // sticky /tmp
        user = 1000
        precondition(call(124, 4, 0o111) == .value(0))
        user = 2000
        precondition(call(33, path("data")) == .value(0))
        precondition(call(5, path("data")) == .error(13))
        precondition(call(5, path(".")) == .error(13))
        precondition(call(10, path("data")) == .error(13))
        user = 1000
        precondition(call(124, 4, 0o1777) == .value(0))
        user = 2000
        precondition(call(10, path("data")) == .error(1))
        precondition(call(128, path("data"), path("bad", at: 200)) == .error(1))
        precondition(call(5, path("mine"), 0x201, 0o600) == .value(6))
        user = 1000
        precondition(call(128, path("data"), path("mine", at: 200)) == .value(0))
        precondition(call(551, 6, 4000) == .value(0) && word(4016, 8) == 0)
        precondition(call(10, path("mine")) == .value(0))
        precondition(call(6, 5) == .value(0) && call(6, 6) == .value(0))

        // Removed cwd and directory descriptors pin their inodes, even
        // across fork. They cannot alias a newly created directory.
        var child = fs
        child.onFork()
        precondition(call(503, 3, path("renamed"), 0x800) == .value(0))
        precondition(call(326, 3000, 1024) == .error(2))
        precondition(call(551, 4, 4000) == .value(0) && word(4016, 8) == 0)
        precondition(call(12, path("/")) == .value(0))
        precondition(call(6, 4) == .value(0))
        precondition(call(496, 3, path("renamed"), 0o755) == .value(0))
        precondition(child.call(.init(x0: 4, x1: path("stale"), x2: 0x201, x3: 0o644,
                                      x4: 0, x5: 0, x8: 499), uid: user) == .error(2))
        child.onExit()
        precondition(call(552, atcwd, path("/tmp/a/renamed/stale"), 4000) == .error(2))
        precondition(call(503, 3, path("renamed"), 0x800) == .value(0))
        precondition(call(6, 3) == .value(0))
        precondition(call(137, path("/tmp/a")) == .value(0))

        // A long cwd can be reached through short relative operations.
        // Bound the reconstructed path and reclaim all entries afterwards.
        let long = String(repeating: "x", count: 255)
        precondition(call(12, path("/tmp")) == .value(0))
        for _ in 0..<4 {
            precondition(call(136, path(long), 0o700) == .value(0))
            precondition(call(12, path(long)) == .value(0))
        }
        precondition(call(326, 3000, 1024) == .error(63))
        for _ in 0..<4 {
            precondition(call(12, path("..")) == .value(0))
            precondition(call(137, path(long)) == .value(0))
        }
        for i in 0..<32 { precondition(call(136, path("d\(i)"), 0o755) == .value(0)) }
        precondition(call(136, path("overflow"), 0o755) == .error(28))
        for i in 0..<32 { precondition(call(137, path("d\(i)")) == .value(0)) }

        // Adjacent payload slots must never bleed into a short read or
        // a private mapping. Verify the last byte and the entire zero hole.
        for i in 0..<2 {
            let fd = UInt64(3 + i)
            precondition(call(5, path("end\(i)"), 0x202, 0o600) == .value(fd))
            precondition(call(476, fd, path(i == 0 ? "A" : "B"), 1, 65535) == .value(1))
            precondition(call(10, path("end\(i)")) == .value(0))
        }
        for i in 0..<2 {
            let fd = UInt64(3 + i)
            precondition(fs.withContents(fd) { data in
                guard data.count == 65536 && data[65535] == UInt8(65 + i) else { return false }
                for j in 0..<65535 where data[j] != 0 { return false }
                return true
            } == true)
            precondition(call(6, fd) == .value(0))
        }

        // Character devices and hardware failure propagation. The host
        // supplies a known word in place of the guest hardware instruction.
        precondition(call(5, path("/dev/zero"), 2) == .value(3))
        precondition(call(3, 3, 3000, 13) == .value(13) && word(3000, 8) == 0 && word(3008, 5) == 0)
        precondition(call(4, 3, 3000, 13) == .value(13))
        precondition(call(5, path("/dev/random"), 1) == .error(13))
        precondition(call(5, path("/dev/random")) == .value(4))
        precondition(call(5, path("/dev/urandom")) == .value(5))
        precondition(call(3, 4, 3000, 9) == .value(9) && word(3000, 8) == UserSpace.randomWord)
        precondition(word(3008, 1) == 0x11 && call(3, 5, 0, 9) == .error(14))
        user = 0
        precondition(call(54, 3, 0x4004_667a, 3016) == .value(0) && word(3016, 4) == 0)
        precondition(call(5, path("/dev/random"), 1) == .value(6))
        precondition(call(4, 6, 0, 8) == .error(14))
        precondition(call(4, 6, path("A"), 1) == .value(1))
        precondition(call(3, 5, 3000, 8) == .value(8) && word(3000, 8) == UserSpace.randomWord ^ 65)
        precondition(call(3, 5, 3000, 4104) == .value(4104))
        precondition(word(7096, 8) == UserSpace.randomWord)
        UserSpace.randomWord = 0
        precondition(call(3, 5, 3000, 1) == .error(5))
        precondition(call(3, 5, 0, 0) == .value(0))
        fs.onExit()
    }

    // Build a small SBF1 directory with cycles and exact hop limits that
    // cannot be exercised by the pinned distribution image alone.
    static func linkFixture() -> Data {
        var children: [(String, String?)] = [
            ("absolute", "/tmp"), ("cycle", "cycle"), ("dev", nil), ("empty", nil),
            ("long", String(repeating: "x", count: 1022)), ("relative", "tmp"), ("tmp", nil)
        ]
        for i in 0...32 { children.append(("link\(i)", i == 32 ? "tmp" : "link\(i + 1)")) }
        children.sort { $0.0 < $1.0 }
        let count = children.count + 1
        let table = 4096
        let strings = table + count * 48
        var bytes = [UInt8](repeating: 0, count: strings)
        func put(_ offset: Int, _ value: Int, width: Int = 4) {
            for i in 0..<width { bytes[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
        }
        put(0, 0x31464253)
        put(4, Int(Platform.machine))
        put(12, count)
        put(16, table)
        put(20, strings)
        var payload = 24
        var directorySize = 64
        for i in 0..<count {
            let (name, target): (String, String?) = i == 0 ? ("", nil) : children[i - 1]
            let record = table + i * 48
            let path = Array(("/" + name).utf8)
            put(record + 4, 1024 + i)
            put(record + 8, target == nil ? 0o40755 : 0o120755)
            put(record + 20, i == 0 ? 4 : (target == nil ? 2 : 1))
            put(record + 28, bytes.count)
            put(record + 32, path.count, width: 2)
            put(record + 34, path.count - 1, width: 2)
            if name == "empty" {
                put(record + 8, 0o100755)
                put(record + 20, 1)
                put(record + 36, table) // page-aligned, zero bytes
            } else if let target {
                put(record + 36, payload)
                put(record + 44, target.utf8.count)
                for byte in target.utf8 { bytes[payload] = byte; payload += 1 }
            } else {
                put(record + 36, i == 0 ? 1 : count)
                put(record + 40, i == 0 ? children.count : 0)
                put(record + 44, 64)
            }
            if i != 0 { directorySize += (24 + path.count + 7) & ~7 }
            bytes.append(contentsOf: path)
        }
        precondition(payload <= table)
        put(table + 44, directorySize)
        put(8, bytes.count)
        return Data(bytes)
    }

    static func fullFilesystem() throws {
        var fs = Filesystem()
        defer { fs.onExit(); Platform.base = Data() }
        let atcwd: UInt64 = 0xffff_ff9c
        let word = UserSpace.word
        let text = UserSpace.text
        func path(_ name: String) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return 1
        }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0,
                  _ c: UInt64 = 0, _ d: UInt64 = 0, uid: UInt64 = 1000) -> ResultCode? {
            fs.groups = GroupSet(uid)
            return fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: 0, x5: 0, x8: number), uid: uid)
        }

        precondition(call(161, path("/bin/sh"), 512, uid: 0) == .error(45)) // compact world
        Platform.base = linkFixture()
        UserSpace.randomWord = 0x1122_3344_5566_7788
        precondition(call(161, path("/tmp"), 512, uid: 0) == .value(0))
        precondition(fs.mountID(handle: 512, uid: 0) == .value(3))
        precondition(call(565, 512, path("/tmp/dir"), uid: 0) == .error(1))
        precondition(call(161, path("/dev/console"), 512, uid: 0) == .error(45))
        precondition(call(161, path("/absolute"), 512, uid: 0) == .value(0))
        precondition(fs.mountID(handle: 512, uid: 0) == .value(3))
        precondition(call(160, path("/absolute"), 512, uid: 0) == .value(0))
        precondition(call(567, 512, 640, 100, uid: 0) == .value(4) && word(640, 4) == 0x706d742f)
        precondition(call(298, 512, 0, uid: 0) == .error(31)) // no symlink traversal by handle
        precondition(call(161, path("/empty"), 8180, uid: 0) == .error(14))
        precondition(call(161, path("/empty"), 512, uid: 0) == .value(0))
        precondition(call(565, 512, path("/tmp/new"), uid: 0) == .error(18))
        precondition(call(565, 512, path("/new"), uid: 0) == .error(30))
        precondition(word(512, 8) == (143 << 32 | 1) && word(520, 4) == 20)
        precondition(fs.mountID(handle: 512, uid: 0) == .value(1))
        precondition(fs.mountID(handle: 512, uid: 1000) == .error(1))
        precondition(call(553, 512, 1024) == .error(1) && call(298, 512) == .error(1))
        precondition(call(567, 512, 640, 4) == .error(1) && call(161, path("/empty"), 640) == .error(1))
        precondition(call(553, 8180, 1024, uid: 0) == .error(14))
        precondition(call(553, 512, .max, uid: 0) == .error(14))
        precondition(call(298, 512, 1, uid: 0) == .error(30)) // read-only
        precondition(call(298, 512, 0x400, uid: 0) == .error(30)) // O_TRUNC
        precondition(call(298, 512, 0x200, uid: 0) == .error(22)) // O_CREAT
        precondition(call(298, 512, 0x20000, uid: 0) == .error(20))
        precondition(call(298, 512, 0x100000, uid: 0) == .value(3))
        fs.onExec()
        precondition(call(6, 3) == .error(9))
        for i in 512..<540 {
            UserSpace.memory[i] ^= 1
            precondition(call(553, 512, 1024, uid: 0) == .error(70))
            precondition(call(298, 512, uid: 0) == .error(70))
            UserSpace.memory[i] ^= 1
        }
        precondition(call(553, 512, 1024, uid: 0) == .value(0))
        // Even a well-formed index cannot reveal a vnode covered by tmpfs.
        let covered = BaseImage.lookup(BaseImage.root, "tmp".utf8Span.span)!
        let inode = BaseImage.stat(covered)!.inode
        for i in 0..<4 {
            let byte = UInt8(truncatingIfNeeded: inode >> (8 * i))
            UserSpace.memory[524 + i] = byte
            UserSpace.memory[528 + i] = ~byte
        }
        precondition(call(553, 512, 1024, uid: 0) == .error(70))
        precondition(call(161, path("/"), 512, uid: 0) == .value(0))
        precondition(call(298, 512, 0x20000, uid: 0) == .value(3))
        precondition(call(564, 3, path("empty"), 640, 0x2000, uid: 0) == .value(0))
        precondition(call(564, 3, path("../empty"), 640, 0x2000, uid: 0) == .error(93))
        precondition(call(564, 3, path("/empty"), 640, 0x2000, uid: 0) == .error(93))
        precondition(call(564, 3, path("empty"), 640, 0x4000, uid: 0) == .error(22))
        precondition(call(6, 3) == .value(0))
        precondition(BaseImage.active && !fs.canExecute(path("/bin/sh")))
        expectExecError(fs, path("/cycle"), 62)
        expectExecError(fs, path("/empty"), 8)
        precondition(call(33, path("/cycle")) == .error(62))
        precondition(call(33, path("/long/suffix")) == .error(63))
        precondition(call(33, path("/link0")) == .error(62))
        precondition(call(33, path("/link1")) == .value(0)) // exactly 32 hops
        precondition(call(136, path("/absolute/a"), 0o755) == .value(0))
        precondition(call(5, path("/relative/a/f"), 0x202, 0o600) == .value(3))
        precondition(fs.mountID(path: path("/absolute/a")) == .value(3))
        precondition(fs.mountID(descriptor: 3) == .value(3) && fs.mountID(descriptor: 0) == .value(2))
        precondition(fs.temporaryUsage == (2, 32, 65536))
        precondition(call(10, path("/tmp/a/f")) == .value(0) && fs.temporaryUsage.used == 2)
        precondition(call(6, 3) == .value(0) && fs.temporaryUsage.used == 1)
        precondition(call(137, path("/relative/a")) == .value(0) && fs.temporaryUsage.used == 0)
        precondition(call(58, path("/cycle"), 3000, 5) == .value(5))
        precondition(call(5, path("/cycle"), 0x100) == .error(31))

        // The optional second argument points at the real base.img. Map
        // it read-only instead of allocating a second copy of the archive.
        guard CommandLine.arguments.count > 2 else { return }
        let url = URL(fileURLWithPath: CommandLine.arguments[2])
        Platform.base = try Data(contentsOf: url, options: .alwaysMapped)
        precondition(BaseImage.active && BaseImage.count > 30_000)
        // The ordinary fstat serializer and the BSP's AP snapshot must
        // produce identical FreeBSD stat bytes. Exercise distinct base-image
        // metadata, a rights reduction, and reuse of the same descriptor.
        func checkStatSnapshot(_ fd: UInt64) -> [UInt8] {
            precondition(call(551, fd, 4000, uid: 0) == .value(0))
            guard let frozen = fs.workerFstat(fd) else {
                preconditionFailure("regular base file needs a stat snapshot")
            }
            let bytes = Array(UserSpace.memory[4000..<4224])
            for i in 0..<224 { precondition(frozen.bytes[i] == bytes[i]) }
            return bytes
        }
        guard case .value(let statFD) = call(5, path("/rescue/sh"), uid: 0) else {
            preconditionFailure("base executable open failed")
        }
        let executableStat = checkStatSnapshot(statFD)
        precondition(UserSpace.write(3000, 16) {
            $0.put(0, (1 << 57) | 0x80000)
            $0.put(8, 1 << 58)
        })
        func restrictStat() -> ResultCode {
            fs.capabilityCall(.init(x0: statFD, x1: 3000, x2: 0, x3: 0,
                                    x4: 0, x5: 0, x8: 533))
        }
        precondition(restrictStat() == .value(0))
        _ = checkStatSnapshot(statFD)
        precondition(UserSpace.write(3000, 16) {
            $0.put(0, 1 << 57)
            $0.put(8, 1 << 58)
        })
        precondition(restrictStat() == .value(0))
        precondition(fs.workerFstat(statFD) == nil)
        precondition(fs.capability(statFD)?.allows(0x80000) == false)
        precondition(call(6, statFD, uid: 0) == .value(0))
        precondition(call(5, path("/etc/passwd"), uid: 0) == .value(statFD))
        let passwdStat = checkStatSnapshot(statFD)
        precondition(passwdStat != executableStat)
        precondition(call(6, statFD, uid: 0) == .value(0))
        precondition(call(161, path("/rescue/sh"), 512, uid: 0) == .value(0))
        precondition(call(161, path("/rescue/echo"), 640, uid: 0) == .value(0))
        precondition(UserSpace.memory[512..<540] == UserSpace.memory[640..<668])
        precondition(call(298, 512, 0, uid: 0) == .value(3))
        precondition(call(3, 3, 720, 4) == .value(4) && word(720, 4) == 0x464c457f)
        precondition(call(6, 3) == .value(0))
        // The stock pam_xdg sequence uses a root-owned prefix, directory
        // fds, fchownat and an exclusive per-session file in /var/run.
        precondition(fs.mountID(path: path("/var/run")) == .value(3))
        precondition(call(33, path("/var/run/ppp")) == .value(0))
        precondition(call(136, path("/var/run/xdg"), 0o711) == .error(13))
        precondition(call(136, path("/var/run/xdg"), 0o711, uid: 0) == .value(0))
        precondition(call(33, path("/tmp/xdg")) == .error(2))
        precondition(call(5, path("/var/run/xdg"), 0x20100, uid: 0) == .value(3))
        precondition(call(496, 3, path("test"), 0o700, uid: 0) == .value(0))
        precondition(call(491, 3, path("test"), 1000, 101, uid: 0) == .value(0))
        precondition(call(552, 3, path("test"), 4000, 0) == .value(0))
        precondition(word(4024, 2) == 0o40700 && word(4028, 4) == 1000 && word(4032, 4) == 101)
        precondition(call(499, 3, path("test/xdg_session.1"), 0xa00, 0o700, uid: 0) == .value(4))
        precondition(call(499, 3, path("test/xdg_session.1"), 0xa00, 0o700, uid: 0) == .error(17))
        precondition(call(6, 4) == .value(0))
        precondition(call(12, path("/var/run/xdg/test")) == .value(0))
        precondition(call(326, 3000, 1024) == .value(0) && text(3000) == "/var/run/xdg/test")
        precondition(call(12, path("../../..")) == .value(0))
        precondition(call(326, 3000, 1024) == .value(0) && text(3000) == "/var")
        precondition(call(503, 3, path("test/xdg_session.1"), 0, uid: 0) == .value(0))
        precondition(call(503, 3, path("test"), 0x800, uid: 0) == .value(0))
        precondition(call(6, 3) == .value(0))
        precondition(call(137, path("/var/run/xdg"), uid: 0) == .value(0))
        precondition(call(12, path("/")) == .value(0))

        // sort(1) uses mkstemp under /var/tmp, closes the fd, then reopens
        // the name for writing and reading before unlinking the spill file.
        precondition(fs.mountID(path: path("/var/tmp")) == .value(3))
        precondition(call(552, atcwd, path("/var/tmp"), 4000) == .value(0))
        precondition(word(4024, 2) == 0o041777)
        precondition(call(33, path("/var/tmp"), 3) == .value(0))
        precondition(call(33, path("/var/tmp/vi.recover")) == .value(0))
        let beforeSort = fs.temporaryUsage.used
        let spill = "/var/tmp/.bsdsort.0123456789"
        precondition(call(499, atcwd, path(spill), 0xa02, 0o600) == .value(3))
        precondition(call(499, atcwd, path(spill), 0xa02, 0o600) == .error(17))
        precondition(call(551, 3, 4000) == .value(0))
        precondition(word(4024, 2) == 0o100600 && word(4028, 4) == 1000)
        precondition(call(6, 3) == .value(0))
        precondition(call(5, path(spill), 0x601, 0o600) == .value(3))
        precondition(call(4, 3, path("z\na\n"), 4) == .value(4))
        precondition(call(6, 3) == .value(0))
        precondition(call(33, path("/tmp/.bsdsort.0123456789")) == .error(2))
        precondition(call(33, path("/var/run/.bsdsort.0123456789")) == .error(2))
        precondition(call(10, path(spill), uid: 2000) == .error(1))
        precondition(call(12, path("/var/tmp")) == .value(0))
        precondition(call(326, 3000, 1024) == .value(0) && text(3000) == "/var/tmp")
        precondition(call(5, path(".bsdsort.0123456789")) == .value(3))
        precondition(call(3, 3, 3000, 4) == .value(4) && word(3000, 4) == 0x0a610a7a)
        precondition(call(6, 3) == .value(0))
        precondition(call(10, path(spill)) == .value(0) && fs.temporaryUsage.used == beforeSort)
        precondition(call(12, path("..")) == .value(0))
        precondition(call(326, 3000, 1024) == .value(0) && text(3000) == "/var")
        precondition(call(5, path(".bsdsort.0123456789"), 0xa02, 0o600) == .error(30))
        precondition(call(12, path("/")) == .value(0))

        precondition(call(33, path("/etc/motd")) == .error(2))
        precondition(call(5, path("/etc/master.passwd")) == .error(13))
        precondition(call(33, path("/root/.profile")) == .error(13))
        precondition(call(5, path("/etc/master.passwd"), uid: 0) == .value(3))
        precondition(call(6, 3) == .value(0))
        precondition(call(5, path("/etc/passwd"), 1, uid: 0) == .error(30))
        precondition(call(5, path("/etc/termcap"), 0xa01) == .error(17))
        precondition(call(552, atcwd, path("/etc/termcap"), 4000, 0x200) == .value(0))
        precondition(word(4024, 2) & 0o170000 == 0o120000 && word(4112, 8) == 23 && word(4064, 8) > 0)
        precondition(call(552, atcwd, path("/etc/termcap"), 4000) == .value(0))
        let termcap = word(4008, 8)
        precondition(word(4024, 2) & 0o170000 == 0o100000 && word(4112, 8) > 100_000)
        precondition(call(552, atcwd, path("/usr/share/misc/termcap"), 4000) == .value(0))
        precondition(word(4008, 8) == termcap)
        precondition(call(5, path("/etc")) == .value(3))
        UserSpace.memory[3004] = 0xff
        precondition(call(500, 3, path("termcap"), 3000, 4) == .value(4))
        precondition(word(3000, 5) == 0xff7273752f) // truncated /usr, no terminating NUL
        precondition(call(58, path("/etc/passwd"), 3000, 100) == .error(22))
        precondition(call(6, 3) == .value(0))
        precondition(call(12, path("/usr/lib/include/sys")) == .value(0))
        precondition(call(326, 3000, 1024) == .value(0) && text(3000) == "/usr/include/sys")
        precondition(fs.canExecute(path("../../bin/tar")))
        precondition(!fs.canExecute(path("/etc/passwd")))
        expectExecError(fs, path("/etc/passwd"), 13)
        expectExecError(fs, path("/root/not-present"), 13, uid: 1000)
        expectExecError(fs, path("/sbin/shutdown"), 13, uid: 1000)
        // Pin the resolved target as root. Replacing the symlink cannot
        // grant a different user permission to run the original binary.
        let alias = Array("/tmp/exec-link".utf8) + [0]
        UserSpace.memory.replaceSubrange(200..<(200 + alias.count), with: alias)
        precondition(call(57, path("/sbin/shutdown"), 200, uid: 0) == .value(0))
        precondition(call(5, 200, 0, uid: 0) == .value(3))
        precondition(call(10, 200, uid: 0) == .value(0))
        precondition(call(57, path("/bin/sh"), 200, uid: 0) == .value(0))
        fs.groups = GroupSet(1000)
        guard case .error(13) = fs.descriptorExecutable(3, uid: 1000, { _, _ in true }) else {
            preconditionFailure("descriptor must recheck current credentials")
        }
        fs.groups.insert(0)
        guard case .value(true) = fs.descriptorExecutable(3, uid: 1000, { path, bytes in
            path.equals("/sbin/shutdown") && bytes.count > 0
        }) else { preconditionFailure("descriptor must retain the old target") }
        precondition(call(6, 3, uid: 0) == .value(0) && call(10, 200, uid: 0) == .value(0))
        fs.groups = GroupSet(1000)
        fs.groups.insert(0)
        precondition(fs.withExecutable(path("/sbin/shutdown"), uid: 1000) { $0.count > 0 } == true)
        precondition(fs.withExecutable(path("/rescue/echo")) { $0.count > 1_000_000 } == true)
        precondition(call(552, atcwd, path("/rescue/echo"), 4000) == .value(0))
        let rescue = word(4008, 8)
        precondition(word(4016, 8) > 100)
        precondition(call(552, atcwd, path("/rescue/sh"), 4000) == .value(0) && word(4008, 8) == rescue)
        precondition(call(5, path("/")) == .value(3))
        precondition(fs.mountID(descriptor: 3) == .value(1))
        precondition(call(551, 3, 4000) == .value(0))
        let size = word(4112, 8)
        precondition(call(554, 3, 3000, 1000) == .value(size))
        var names: [String] = []
        var offset = 3000
        while offset < 3000 + Int(size) {
            names.append(text(offset + 24))
            let length = Int(word(offset + 16, 2))
            precondition(length >= 32 && length % 8 == 0)
            offset += length
        }
        precondition(names.prefix(3) == [".", "..", "COPYRIGHT"])
        precondition(names.contains("boot") && names.contains("dev") && names.contains("tmp"))
        precondition(call(554, 3, 3000, 1000) == .value(0))
        precondition(call(5, path("/dev/zero")) == .value(4))
        precondition(call(136, path("/tmp/smoke"), 0o700) == .value(0))
        precondition(call(137, path("/tmp/smoke")) == .value(0))
    }

    static func volatileHandles() {
        var fs = Filesystem(), child = Filesystem()
        defer { fs.onExit(); child.onExit() }
        func path(_ name: String, at: Int = 1) -> UInt64 {
            let data = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(at..<(at + data.count), with: data)
            return UInt64(at)
        }
        func frame(_ n: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0) -> UserFrame {
            UserFrame(x0: a, x1: b, x2: c, x3: 0, x4: 0, x5: 0, x8: n)
        }
        precondition(fs.call(frame(136, path("/tmp/inside"), 0o755)) == .value(0))
        precondition(fs.call(frame(5, path("/tmp/outside"), 0xa02, 0o600)) == .value(3))
        precondition(fs.call(frame(161, path("/tmp/outside"), 512)) == .value(0))
        let stat = frame(553, 512, 1024)
        precondition(fs.call(stat) == .value(0))
        let inode = UserSpace.word(1032)
        precondition(child.call(frame(61, path("/tmp/inside"))) == .value(0))
        precondition(child.call(frame(565, 512, path("/hidden"))) == .error(70))
        precondition(fs.call(frame(565, 512, path("/tmp/inside/name"))) == .value(0))
        precondition(child.call(stat) == .value(0) && UserSpace.word(1040) == 2)
        precondition(child.call(frame(565, 512, path("/second"))) == .value(0))
        precondition(child.call(frame(10, path("/name"))) == .value(0))
        precondition(child.call(frame(10, path("/second"))) == .value(0))
        precondition(child.call(stat) == .error(70))
        precondition(fs.call(frame(9, path("/tmp/outside"), path("/tmp/alias", at: 64)), uid: 7) == .error(1))
        precondition(fs.call(frame(10, path("/tmp/outside"))) == .value(0))
        precondition(fs.call(frame(6, 3)) == .value(0))
        precondition(fs.call(frame(5, path("/tmp/outside"), 0xa02, 0o600)) == .value(3))
        precondition(fs.call(frame(551, 3, 1024)) == .value(0) && UserSpace.word(1032) == inode)
        precondition(fs.call(stat) == .error(70))
        precondition(fs.call(frame(565, 512, path("/tmp/stale"))) == .error(70))
        precondition(fs.call(frame(10, path("/tmp/outside"))) == .value(0))
        precondition(fs.call(frame(137, path("/tmp/inside"))) == .value(0))
    }

    static func terminalOwnership() {
        var fs = Filesystem()
        var user: UInt64 = 1000
        fs.groups = GroupSet(100)
        defer { fs.onExit() }
        func path(_ name: String) -> UInt64 {
            let bytes = Array(name.utf8) + [0]
            UserSpace.memory.replaceSubrange(1...bytes.count, with: bytes)
            return 1
        }
        func call(_ number: UInt64, _ a: UInt64, _ b: UInt64 = 0, _ c: UInt64 = 0,
                  _ d: UInt64 = 0, _ e: UInt64 = 0) -> ResultCode? {
            fs.call(.init(x0: a, x1: b, x2: c, x3: d, x4: e, x5: 0, x8: number), uid: user)
        }
        let word = UserSpace.word
        precondition(call(5, path("/dev/ttyu0"), 2) == .error(13))
        precondition(call(33, path("/dev/console"), 4) == .error(13))
        precondition(call(15, path("/dev/ttyu0"), 0o666) == .error(1))
        precondition(call(16, path("/dev/console"), user, 100) == .error(1))
        precondition(call(35, 1, 0) == .error(1))
        precondition(call(4, 1, path("ok"), 2) == nil) // inherited console remains open
        precondition(call(5, path("/dev"), 0x20000) == .value(3))

        // getty resets the console. login clears flags before assigning
        // owner and tty group. All paths and open fds see one inode.
        user = 0
        precondition(call(16, path("/dev/ttyu0"), 0, 0) == .value(0))
        precondition(call(15, path("/dev/ttyu0"), 0o600) == .value(0))
        precondition(call(34, path("/dev/ttyu0"), 0) == .value(0))
        precondition(call(35, 1, 2) == .error(22) && call(35, 1, .max) == .error(45))
        precondition(call(540, 3, path("ttyu0"), 0, 0x200) == .value(0))
        precondition(call(491, 3, path("ttyu0"), 1000, 4, 0x1000) == .error(22))
        precondition(call(491, 3, path("ttyu0"), 1000, 4, 0x200) == .value(0))
        precondition(call(490, 3, path("console"), 0o620, 0) == .value(0))
        precondition(call(551, 1, 4000) == .value(0))
        precondition(word(4008, 8) == 34 && word(4024, 2) == 0o020620)
        precondition(word(4028, 4) == 1000 && word(4032, 4) == 4)
        user = 1000
        precondition(call(5, path("/dev/console"), 2) == .value(4))
        precondition(call(35, 4, 0) == .error(1)) // device chflags requires privilege
        precondition(call(123, 4, 2000, 100) == .error(1))
        precondition(call(123, 4, .max, 42) == .error(1))
        precondition(call(123, 4, 0xffff_ffff, 100) == .value(0))
        fs.groups.insert(4)
        precondition(call(123, 4, .max, 4) == .value(0))
        precondition(call(124, 4, 0o020) == .value(0))
        precondition(call(33, path("/dev/ttyu0"), 2) == .error(13)) // owner class takes priority
        precondition(call(490, 4, path(""), 0o620, 0x4000) == .value(0))
        user = 2000
        precondition(call(33, path("/dev/ttyu0"), 2) == .value(0))
        precondition(call(33, path("/dev/ttyu0"), 4) == .error(13))
        fs.groups = GroupSet(200)
        precondition(call(33, path("/dev/ttyu0"), 2) == .error(13))
        precondition(call(124, 4, 0o666) == .error(1))
        user = 0
        precondition(call(254, path("/dev/console"), 0, 0) == .value(0))
        precondition(call(274, path("/dev/ttyu0"), 0o600) == .value(0))
        precondition(call(575, 3, .max) == .value(0))

        // Group ownership on writable files follows the effective group
        // and grants access through either primary or supplementary groups.
        user = 2000
        precondition(call(5, path("/tmp/group"), 0x202, 0o640) == .value(3))
        precondition(call(551, 3, 4000) == .value(0))
        precondition(word(4028, 4) == user && word(4032, 4) == 200)
        user = 1000
        fs.groups = GroupSet(100)
        precondition(call(33, path("/tmp/group"), 4) == .error(13))
        fs.groups.insert(200)
        precondition(call(33, path("/tmp/group"), 4) == .value(0))
        precondition(call(33, path("/tmp/group"), 2) == .error(13))
        user = 0
        precondition(call(10, path("/tmp/group")) == .value(0))
    }
}

#endif
