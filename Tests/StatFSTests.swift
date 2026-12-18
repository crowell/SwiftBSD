import Synchronization

enum ResultCode: Equatable { case value(UInt64), error(UInt64) }
struct UserFrame { let x0, x1, x2, x8: UInt64 }
enum Platform {
    static func withBase<T>(_ body: (Span<UInt8>) -> T) -> T { body([UInt8](repeating: 0, count: 12289).span) }
    static func withWorld<T>(_ body: (Span<UInt8>) -> T) -> T { body([UInt8](repeating: 0, count: 4096).span) }
    static func withRescue<T>(_ body: (Span<UInt8>) -> T) -> T { body([UInt8](repeating: 0, count: 1024).span) }
}
enum World { static let count = 50 }
enum BaseImage {
    static let active = CommandLine.arguments.contains("--full")
    static let count = 4
    struct Metadata { let inode: UInt64 }
    static func stat(_ index: Int) -> Metadata? {
        // Two of four directory entries share the same underlying inode.
        Metadata(inode: index == 3 ? 1025 : UInt64(index + 1024))
    }
}
struct Filesystem {
    static func publicMount(_ id: UInt64) -> UInt64 { id }
    static let liveMounts: UInt64 = 0
    static func mountNumber(_ ordinal: UInt64) -> UInt64 { 0 }
    static func describeMount(_ id: UInt64, _ body: (Span<UInt8>, Bool, Bool) -> Void) -> Bool { false }
    static let rootType: UInt64 = 143
    func mountID(handle: UInt64, uid: UInt64) -> ResultCode {
        guard handle != 0 else { return .error(14) }
        guard uid == 0 else { return .error(1) }
        return handle == 1 ? .value(1) : .error(70)
    }
    var expectUsage = false
    var used = 2
    var temporaryUsage: (used: Int, capacity: Int, slotBytes: Int) {
        precondition(expectUsage)
        return (used, 32, 65536)
    }
    func mountID(path: UInt64, uid: UInt64) -> ResultCode {
        if path == 0 { return .error(14) }
        if path == 4 && uid != 0 { return .error(13) }
        return path <= 3 ? .value(path) : .error(2)
    }
    func mountID(descriptor: UInt64) -> ResultCode {
        descriptor < 3 ? .value(descriptor + 1) : .error(9)
    }
}
extension MutableSpan where Element == UInt8 {
    mutating func storeWord(_ value: UInt64, at offset: Int) {
        for i in 0..<8 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8)) }
    }
}
enum UserSpace {
    private static let memory = Mutex([UInt8](repeating: 0xaa, count: 8192))
    static func write(_ va: UInt64, _ n: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard va > 0, va < 8192, n <= 8192 - va else { return false }
        memory.withLock { page in
            let range = Int(va)..<Int(va + n)
            var part = Array(page[range])
            var span = part.mutableSpan
            body(&span)
            page.replaceSubrange(range, with: part)
        }
        return true
    }
    static func word(_ offset: Int) -> UInt64 {
        memory.withLock { $0[offset..<(offset + 8)].reversed().reduce(0) { $0 << 8 | UInt64($1) } }
    }
    static func text(_ offset: Int) -> String {
        memory.withLock { String(decoding: $0[offset...].prefix { $0 != 0 }, as: UTF8.self) }
    }
}

@main
struct StatFSTests {
    static func main() {
        var fs = Filesystem()
        func call(_ n: UInt64, _ x0: UInt64, _ x1: UInt64, _ x2: UInt64 = 0) -> ResultCode? {
            Mounts.call(UserFrame(x0: x0, x1: x1, x2: x2, x8: n), fs: fs, uid: 1000)
        }
        let word = UserSpace.word
        let text = UserSpace.text
        let root = 8, dev = root + 2344, tmp = dev + 2344
        precondition(call(558, 0, 0) == .error(14))
        precondition(call(558, 1, 8) == .error(1))
        let handle = UserFrame(x0: 1, x1: 8, x2: 0, x8: 558)
        precondition(Mounts.call(handle, fs: fs) == .value(0) && word(8 + 192) == 143 << 32 | 1)
        precondition(call(557, 0, 0, 1) == .value(3))
        precondition(call(557, 8, 0, 2) == .value(3))
        precondition(call(557, 8, 2343, 1) == .value(0))
        precondition(call(557, 8, 4687, 2) == .value(1))
        precondition(word(dev) == 0xaaaa_aaaa_aaaa_aaaa)
        fs.expectUsage = true
        precondition(call(557, 8, 7032, 1) == .value(3))
        precondition(word(tmp + 2344) == 0xaaaa_aaaa_aaaa_aaaa)
        precondition(word(root) == (143 << 32 | 0x20140518))
        precondition(word(root + 8) == 0x5009 && word(root + 16) == 4096)
        precondition(word(root + 32) == (BaseImage.active ? 4 : 2))
        precondition(word(root + 40) == 0 && word(root + 48) == 0)
        precondition(word(root + 56) == (BaseImage.active ? 3 : 66))
        precondition(word(root + 184) == 255 && word(root + 192) == (143 << 32 | 1))
        precondition(word(root + 200) == 0 && word(root + 272) == 0)
        precondition(text(root + 280) == "swiftbsd" && text(root + 1320) == "/")
        precondition(text(root + 296) == (BaseImage.active ? "base" : "world"))
        precondition(text(dev + 280) == "devfs" && text(dev + 1320) == "/dev")
        precondition(word(dev + 16) == 512 && word(dev + 32) == 2 && word(dev + 40) == 2)
        precondition(text(tmp + 280) == "tmpfs" && text(tmp + 1320) == "/tmp")
        precondition(word(tmp + 8) == 0x0800100c) // MNT_ACLS on the volatile mount
        precondition(word(tmp + 16) == 65536 && word(tmp + 32) == 32)
        precondition(word(tmp + 40) == 30 && word(tmp + 48) == 30)
        precondition(word(tmp + 56) == 33 && word(tmp + 64) == 30)
        fs.used = 32
        precondition(call(555, 3, 8) == .value(0))
        precondition(word(root + 40) == 0 && word(root + 64) == 0)
        fs.expectUsage = false
        precondition(call(556, 1, 8) == .value(0) && text(root + 1320) == "/dev")
        precondition(call(555, 4, 8) == .error(13))
        precondition(call(555, 5, 8) == .error(2))
        precondition(call(555, 0, 8) == .error(14))
        precondition(call(556, .max, 8) == .error(9))
        precondition(call(555, 1, 0) == .error(14))
        precondition(call(556, 1, .max) == .error(14))
        precondition(call(557, 8, 7032, 3) == .error(22))
        precondition(call(557, 8, .max, 1) == .error(22))
        fs.expectUsage = true
        precondition(call(557, 2000, 7032, 1) == .error(14))
        print("FreeBSD statfs tests passed")
    }
}
