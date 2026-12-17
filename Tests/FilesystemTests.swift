import Foundation

// Host substitutes for the syscall frame, embedded payload and checked user
// memory helpers. Test against the actual packed FreeBSD image.
enum ResultCode: Equatable { case value(UInt64), error(UInt64) }
struct UserFrame {
    var x0, x1, x2, x3, x4, x5, x8: UInt64
}
enum Platform {
    static var world: [UInt8] = []
    static var machine: UInt16 = 0
    static func withWorld<T>(_ body: (Span<UInt8>) -> T) -> T {
        body(world.span)
    }

    static func withRescue<T>(_ body: (Span<UInt8>) -> T) -> T {
        body([127, 69, 76, 70].span)
    }
}
enum UserSpace {
    static var memory = [UInt8](repeating: 0xee, count: 8192)
    static func string<T>(_ address: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard address > 0, address < memory.count,
              let nul = memory[Int(address)...].firstIndex(of: 0) else { return nil }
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
@main
struct FSTests {
    static func main() throws {
        let archive = URL(fileURLWithPath: CommandLine.arguments[1])
        Platform.world = Array(try Data(contentsOf: archive))
        Platform.machine = UInt16(Platform.world[4]) | UInt16(Platform.world[5]) << 8
        precondition(Platform.machine == 183 || Platform.machine == 62)
        precondition(World.count > 0)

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
        precondition(call(42, 0) == nil && call(3, 0) == nil && call(4, 1) == nil)
        precondition(!Filesystem.executable(path("/rescue")) && !Filesystem.executable(path("/etc/motd")))
        for name in ["ls", "cat", "echo", "pwd", "test", "sh"] {
            precondition(Filesystem.executable(path("/etc/..//rescue/./" + name)))
        }
        precondition(call(551, 1, 4000) == .value(0))
        precondition(word(4024, 2) == 0o020666 && word(4128, 4) == 4096 && word(4223, 2) == 0xee00)
        precondition(call(552, atcwd, path("/etc"), 4000, 0x200) == .value(0))
        precondition(word(4008, 8) == 3 && word(4024, 2) == 0o40555)
        precondition(call(499, atcwd, path("/"), 0x120000) == .value(3))
        precondition(call(92, 3, 21) == .value(0) && call(92, 3, 1) == .value(1))
        precondition(call(3, 3, 3000, 1) == .error(21))
        precondition(call(554, 3, 3000, 31, 3500) == .error(22))
        precondition(call(554, 3, 8200, 32, 3500) == .error(14))
        precondition(call(554, 3, 3000, 64, 3500) == .value(64))
        precondition(word(3500, 8) == 0 && word(3008, 8) == 32 && text(3024) == "." && text(3056) == "..")
        precondition(call(554, 3, 3000, 4096, 3500) == .value(224))
        precondition(word(3500, 8) == 64 && word(3032, 8) == 3 && word(3016, 2) == 32 && word(3018, 1) == 4)
        precondition(word(3020, 2) == 3 && text(3024) == "bin" && text(3056) == "etc")
        precondition(call(554, 3, 3000, 4096, 3500) == .value(0) && word(3500, 8) == 288)
        precondition(call(499, 3, path("etc"), 0x20000) == .value(4))
        precondition(call(499, 4, path("motd"), 0) == .value(5))
        precondition(call(551, 5, 4000) == .value(0))
        precondition(word(4024, 2) == 0o100444 && word(4112, 8) == 21)
        precondition(call(569, 5, 0, 1) == .error(22))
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
                let executable = !fullPath.hasPrefix("/lib/") && !fullPath.hasPrefix("/usr/lib/")
                precondition(fs.canExecute(path(fullPath)) == executable)
                if executable {
                    precondition(fs.withExecutable(path(fullPath)) { $0.count } == data.count)
                }
                precondition(call(499, atcwd, path(fullPath), 0x300000) == .value(3))
                precondition(call(551, 3, 4000) == .value(0) && word(4112, 8) == data.count)
                precondition(fs.withContents(3) { $0.count } == data.count)
                precondition(call(3, 3, 3000, 4) == .value(4) && word(3000, 4) == 0x464c457f)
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
        print("Filesystem tests passed")
    }
}
