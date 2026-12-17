import Foundation
import Synchronization

enum Platform {
    private static let memory = Mutex(([UInt8](), UInt16(183)))
    static var machine: UInt16 { memory.withLock { $0.1 } }

    static func install(_ image: [UInt8], machine: UInt16 = 183) {
        memory.withLock { $0 = (image, machine) }
    }

    static func withBase<T>(_ body: (Span<UInt8>) -> T) -> T {
        // Drop the lock before visiting entries so nested lookups are possible.
        let bytes = memory.withLock { $0.0 }
        return body(bytes.span)
    }
}

private extension Array where Element == UInt8 {
    mutating func put(_ offset: Int, _ value: Int) {
        for i in 0..<4 { self[offset + i] = UInt8(truncatingIfNeeded: value >> (8 * i)) }
    }
}

@main
struct BaseImageTests {
    static func node(_ path: String) -> Int {
        var index = BaseImage.root
        for piece in path.split(separator: "/") {
            guard let next = BaseImage.lookup(index, Array(piece.utf8).span) else {
                fatalError("missing \(path)")
            }
            index = next
        }
        return index
    }

    static func malformed() {
        let table = 4104, file = table + 48, names = file + 48
        var good = [UInt8](repeating: 0, count: names + 3)
        good.put(0, 0x31464253)
        good.put(4, 183)
        good.put(8, good.count)
        good.put(12, 2)
        good.put(16, table)
        good.put(20, names)
        good.put(4096, 0x636261)
        good.put(table + 4, 1024)
        good.put(table + 8, 0o040755)
        good.put(table + 20, 2)
        good.put(table + 28, names)
        good.put(table + 32, 1)
        good.put(table + 36, 1)
        good.put(table + 40, 1)
        good.put(table + 44, 96)
        good.put(file + 4, 1025)
        good.put(file + 8, 0o100444)
        good.put(file + 20, 1)
        good.put(file + 28, names + 1)
        good.put(file + 32, 1 << 16 | 2)
        good.put(file + 36, 4096)
        good.put(file + 44, 3)
        good.replaceSubrange(names..., with: "//x".utf8)
        Platform.install(good)
        precondition(BaseImage.active && BaseImage.count == 2 && node("/x") == 1)
        precondition(BaseImage.contents(1) { $0[0] == 97 && $0.count == 3 } == true)
        for index in [Int.min, -1, 2, Int.max] {
            precondition(BaseImage.stat(index) == nil)
            precondition(BaseImage.lookup(index, [120].span) == nil)
        }
        Platform.install(good, machine: 62)
        precondition(!BaseImage.active)
        for n in [0, 1, 23, 24, table, names, good.count - 1] {
            Platform.install(Array(good.prefix(n)))
            precondition(!BaseImage.active)
        }
        for i in [0, 4, 8, 12, 16, 20, table, table + 8, table + 28, table + 32, table + 36, table + 40] {
            var bad = good
            bad.put(i, -1)
            Platform.install(bad)
            precondition(!BaseImage.active)
        }
        for offset in [0, 4, 8, 20, 28, 32, 36, 40, 44] {
            var bad = good
            bad.put(file + offset, -1)
            Platform.install(bad)
            precondition(BaseImage.stat(1) == nil)
            precondition(BaseImage.contents(1) { _ in true } == nil)
            precondition(BaseImage.lookup(0, [120].span) == nil)
            BaseImage.visit(0) { _, _ in fatalError("visited corrupt entry") }
        }
        for byte: UInt8 in [0, 46, 47] {
            var bad = good
            bad[names + 2] = byte
            Platform.install(bad)
            precondition(BaseImage.path(1) { _ in true } == nil)
        }
        Platform.install([])
        precondition(!BaseImage.active && BaseImage.count == 0)
    }

    static func testRelease(_ url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        precondition(data.count >= 24)
        let machine = UInt16(data[4]) | UInt16(data[5]) << 8
        precondition(machine == 183 || machine == 62)
        Platform.install(Array(data), machine: machine)
        defer { Platform.install([]) }
        precondition(BaseImage.active)
        let count = BaseImage.count
        precondition(count == (machine == 183 ? 31063 : 31327))
        var directories = 0
        var symlinks = 0
        var unique = Set<UInt64>()
        var names = 0
        for i in 0..<count {
            let info = BaseImage.stat(i)!
            switch info.mode & 0o170000 {
            case 0o040000:
                directories += 1
                var previous: [UInt8] = []
                var links: UInt64 = 2
                var size: UInt64 = 64
                BaseImage.visit(i) { name, child in
                    let bytes = (0..<name.count).map { name[$0] }
                    precondition(previous.lexicographicallyPrecedes(bytes))
                    previous = bytes
                    names += 1
                    size += UInt64((24 + name.count + 8) & ~7)
                    let entry = BaseImage.stat(child)!
                    precondition(entry.parent == i)
                    if entry.mode & 0o170000 == 0o040000 { links += 1 }
                    return true
                }
                precondition(info.links == links && info.size == size)
            case 0o120000:
                symlinks += 1
            case 0o100000:
                unique.insert(info.inode)
                precondition(BaseImage.contents(i) { $0.count == info.size } == true)
            default:
                fatalError("unknown file type")
            }
        }
        precondition(names == count - 1)
        precondition(directories == (machine == 183 ? 1730 : 1731))
        precondition(symlinks == (machine == 183 ? 1124 : 1125))
        precondition(unique.count == (machine == 183 ? 15177 : 15384))
        precondition(BaseImage.stat(node("/tmp"))?.mode == 0o041777)
        precondition(BaseImage.stat(node("/etc/master.passwd"))?.mode == 0o100600)
        for path in ["/", "/usr/share/misc", "/bin/sh", "/usr/bin/cc", "/sbin/init",
                     "/libexec/ld-elf.so.1", "/rescue/echo", "/rescue/sh"] {
            let index = node(path)
            let name = BaseImage.path(index) { p in (0..<p.count).map { p[$0] } }
            precondition(name == Array(path.utf8))
            if BaseImage.stat(index)!.mode & 0o170000 == 0o040000 { continue }
            precondition(BaseImage.contents(index) { elf in
                elf.count >= 64 && elf[0] == 127 && elf[1] == 69 && elf[2] == 76 && elf[3] == 70 &&
                elf[18] == machine && elf[19] == 0
            } == true)
        }
        for (first, second) in [("/rescue/sh", "/rescue/echo"), ("/usr/bin/ex", "/usr/bin/vi")] {
            let a = BaseImage.stat(node(first))!, b = BaseImage.stat(node(second))!
            precondition(a.inode == b.inode && a.links == b.links && b.links > 1 && a.size == b.size)
        }
        for (name, target) in [("/etc/termcap", "/usr/share/misc/termcap"), ("/usr/bin/tar", "bsdtar")] {
            let index = node(name)
            precondition(BaseImage.stat(index)!.mode & 0o170000 == 0o120000)
            precondition(BaseImage.contents(index) { p in (0..<p.count).map { p[$0] } } == Array(target.utf8))
        }
        var visited = 0
        BaseImage.visit(node("/usr/bin")) { _, _ in visited += 1; return false }
        precondition(visited == 1)
        precondition(BaseImage.lookup(node("/bin"), Array("missing".utf8).span) == nil)
        precondition(BaseImage.contents(BaseImage.root) { _ in true } == nil)
        print("FreeBSD base image \(machine) passed all \(count) entries")
    }

    static func main() throws {
        malformed()
        for argument in CommandLine.arguments.dropFirst() {
            try testRelease(URL(fileURLWithPath: argument))
        }
        print("Base image tests passed")
    }
}
