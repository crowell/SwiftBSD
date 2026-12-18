import Foundation
import Synchronization

// Host substitutes for the immutable world image and page mapper. Keep the
// production ELF, interpreter selection and initial stack logic under test.
enum Platform {
    static let world = Mutex([UInt8]())
    static let entropy = Mutex<UInt64>(0)
    static var machine: UInt16 {
        world.withLock { UInt16($0[4]) | UInt16($0[5]) << 8 }
    }
    static func withWorld<T>(_ body: (Span<UInt8>) -> T) -> T {
        let snapshot = world.withLock { $0 }
        return body(snapshot.span)
    }
}

// Host-only deterministic sequence. A wrap to zero simulates hardware failure.
func cpu_random() -> UInt64 {
    Platform.entropy.withLock { word in
        word &+= 1
        return word
    }
}

enum UserSpace {
    static let loads = Mutex(0)
    static func loadWithUsage(_ image: ELFImage, _ bytes: Span<UInt8>,
                     linker: ELFImage? = nil, library: Span<UInt8>? = nil, stackLimit: UInt64? = nil) -> MemoryUsage? {
        loads.withLock { $0 += 1 }
        precondition(!bytes.isEmpty && image.entry < ELFImage.linkerBase)
        guard image.interpreted else { return linker == nil && library == nil ? MemoryUsage() : nil }
        guard let linker, let library else { return nil }
        return !library.isEmpty && !linker.interpreted && linker.base == image.interpreterBase ? MemoryUsage() : nil
    }
}

private extension Array where Element == UInt8 {
    mutating func put(_ offset: Int, _ value: UInt64, width: Int = 8) {
        for i in 0..<width {
            self[offset + i] = UInt8(truncatingIfNeeded: value >> (i * 8))
        }
    }
}

@main
struct ELFTests {
    static let table = 64
    static let data = table + 56
    static let code = data + 56

    static func fixture() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 304)
        bytes.put(0, 0x0901_0102_464c_457f)
        bytes.put(16, 0x0000_0001_00b7_0002)
        bytes.put(24, 0x400114)
        bytes.put(32, UInt64(table))
        bytes.put(52, 0x0003_0038_0040, width: 6)
        bytes.put(table, 6)
        bytes.put(table + 8, UInt64(table))
        bytes.put(table + 16, 0x400040)
        bytes.put(table + 32, 168)
        bytes.put(table + 40, 168)
        bytes.put(data, 0x0000_0004_0000_0001)
        bytes.put(data + 16, 0x400000)
        bytes.put(data + 32, 256)
        bytes.put(data + 40, 256)
        bytes.put(data + 48, 4096)
        // Adjacent segments can occupy different bytes of the same page.
        bytes.put(code, 0x0000_0005_0000_0001)
        bytes.put(code + 8, 272)
        bytes.put(code + 16, 0x400110)
        bytes.put(code + 32, 32)
        bytes.put(code + 40, 48)
        bytes.put(code + 48, 4096)
        return bytes
    }

    // A PIE, its ET_DYN interpreter (no PT_INTERP), or a fixed-address
    // dynamically linked executable. AT_PHDR is inferred from the RX load.
    static func dynamicFixture(_ machine: UInt16, fixed: Bool = false, linker: Bool = false) -> [UInt8] {
        let bias: UInt64 = fixed ? 0x400000 : 0
        var bytes = [UInt8](repeating: 0, count: 352)
        bytes.put(0, 0x0901_0102_464c_457f)
        bytes.put(16, 1 << 32 | UInt64(machine) << 16 | (fixed ? 2 : 3))
        bytes.put(24, bias + 316)
        bytes.put(32, 64)
        bytes.put(52, 0x0004_0038_0040, width: 6)
        func header(_ i: Int, _ kind: UInt64, _ flags: UInt64, _ offset: UInt64,
                    _ address: UInt64, _ size: UInt64, _ align: UInt64) {
            let p = 64 + i * 56
            bytes.put(p, kind | flags << 32)
            bytes.put(p + 8, offset)
            bytes.put(p + 16, bias + address)
            bytes.put(p + 32, size)
            bytes.put(p + 40, size)
            bytes.put(p + 48, align)
        }
        if !linker {
            let path = Array("/libexec/ld-elf.so.1\0".utf8)
            header(0, 3, 4, 288, 288, UInt64(path.count), 1)
            bytes.replaceSubrange(288..<(288 + path.count), with: path)
        }
        header(1, 1, 5, 0, 0, 320, 4096)
        header(2, 1, 6, 320, 0x1140, 32, 4096)
        header(3, 2, 6, 320, 0x1140, 32, 8)
        bytes.put(320, 30) // DT_FLAGS followed by DT_NULL
        return bytes
    }

    static func dynamicTests() {
        for machine: UInt16 in [183, 62] {
            let pie = dynamicFixture(machine)
            let fixed = dynamicFixture(machine, fixed: true)
            let rtld = dynamicFixture(machine, linker: true)
            let app = ELFImage.parse(pie.span, machine: machine)!
            precondition(app.interpreted && app.base == 0x200000)
            precondition(app.entry == app.base + 316 && app.phdr == app.base + 64)
            let exec = ELFImage.parse(fixed.span, machine: machine)!
            precondition(exec.interpreted && exec.base == 0 && exec.entry == 0x400000 + 316)
            let linker = ELFImage.parse(rtld.span, machine: machine, linker: true)!
            precondition(!linker.interpreted && linker.base == ELFImage.linkerBase)
            precondition(linker.entry == linker.base + 316 && linker.phdr == linker.base + 64)
            precondition(app.interpreterBase == linker.base)
            var large = pie
            large.put(176 + 40, 64 << 20)
            let wide = ELFImage.parse(large.span, machine: machine)!
            let high = ELFImage.parse(rtld.span, machine: machine, linker: true, highLinker: true)!
            precondition(wide.interpreterBase == ELFImage.highLinkerBase)
            precondition(high.base == wide.interpreterBase && high.entry == high.base + 316)
            precondition(ELFImage.parse(large.span, machine: machine, highLinker: true) == nil)
            precondition(ELFImage.parse(rtld.span, machine: machine) == nil)
            precondition(ELFImage.parse(pie.span, machine: machine, linker: true) == nil)
            precondition(ELFImage.parse(fixed.span, machine: machine, linker: true) == nil)
        }
        let pie = dynamicFixture(183)
        let dynamic = 64 + 3 * 56
        func reject(_ offset: Int, _ value: UInt64, _ width: Int = 8, line: UInt = #line) {
            var bad = pie
            bad.put(offset, value, width: width)
            precondition(ELFImage.parse(bad.span) == nil, "accepted malformed PIE", line: line)
        }
        reject(64 + 8, .max)
        reject(64 + 32, 20) // truncated interpreter path
        reject(288, 0, 1)
        reject(308, 65, 1) // missing NUL
        reject(dynamic, 0) // missing PT_DYNAMIC
        reject(dynamic + 8, .max)
        reject(dynamic + 16, 0x1148) // wrong correspondence to PT_LOAD
        reject(dynamic + 32, 17)
        reject(dynamic + 32, .max)
        reject(dynamic + 40, .max)
        reject(336, 30) // no DT_NULL
        reject(176 + 4, 2, 4) // table is unreadable
        reject(176 + 32, 16) // end of table falls in BSS
        reject(176 + 40, UInt64.max - 0x1140) // relocated address wraps
    }

    static func testWorld(_ image: [UInt8]) {
        Platform.world.withLock { $0 = image }
        let machine = Platform.machine
        precondition(machine == 183 || machine == 62)
        let linker = World.withFile("/libexec/ld-elf.so.1") {
            ELFImage.parse($0, machine: machine, linker: true)
        }!!
        // A missing interpreter in a changed root must not fall back to
        // the boot image or replace the existing user mappings.
        let before = UserSpace.loads.withLock { $0 }
        var requested = false
        let denied = World.withFile("/bin/sh") { bytes in
            Executable.loadELF(bytes, directLinker: false) { _ in requested = true; return nil } == nil
        }
        precondition(denied == true && requested && UserSpace.loads.withLock { $0 } == before)
        var programs = 0
        var scripts = Set<String>()
        for i in 0..<World.count {
            let loaded = World.withEntry(i) { path, bytes -> Bool in
                let name = String(decoding: (0..<path.count).map { path[$0] }, as: UTF8.self)
                guard name.hasPrefix("/bin/") || name.hasPrefix("/sbin/") || name.hasPrefix("/usr/bin/")
                else { return true }
                var args = ExecArguments()
                precondition(args.append(path, environment: false))
                precondition(args.stageScript(bytes, path: path) == nil)
                precondition(args.stageExecPath(path) == nil)
                if args.shellScript { scripts.insert(name) } else { programs += 1 }
                let lastWord = Platform.entropy.withLock { $0 }
                guard let app = Executable.load(bytes, shellScript: args.shellScript) else { return false }
                precondition(Platform.entropy.withLock { $0 } == lastWord + 8)
                precondition(app.image.interpreted && app.start == linker.entry)
                var page = [UInt8](repeating: 0, count: 4096)
                let base: UInt64 = 0x07ff_f000
                var stack = page.mutableSpan
                precondition(InitialStack.make(&stack, base: base, image: app.image,
                                               canary: app.canary, arguments: args) == base)
                func word(_ offset: Int) -> UInt64 {
                    page[offset..<(offset + 8)].reversed().reduce(0) { $0 << 8 | UInt64($1) }
                }
                let argc = Int(word(0))
                if name == "/bin/freebsd-version" { precondition(argc == 2) }
                if name == "/usr/bin/rot13" { precondition(argc == 3) }
                // The dynamic linker owns initial PC. AT_ENTRY names the executable.
                let aux = 8 * (argc + 3)
                var values = [UInt64: UInt64]()
                for slot in stride(from: aux, to: aux + 40 * 16, by: 16) {
                    if word(slot) == 0 { break }
                    values[word(slot)] = word(slot + 8)
                }
                precondition(values[17] == 64)
                precondition(values[15] == word(8)) // argv[0] is verified, including /bin/sh
                let guardOffset = Int(values[16]! - base)
                for i in 0..<8 { precondition(word(guardOffset + 8 * i) == lastWord + UInt64(i + 1)) }
                return values[3] == app.image.phdr && values[7] == linker.base && values[9] == app.image.entry
            }
            precondition(loaded == true, "failed to stage world entry \(i)")
        }
        precondition(programs > 0 && scripts.isSuperset(of: ["/bin/freebsd-version", "/usr/bin/rot13"]))
        print("FreeBSD ELF machine \(machine) staged \(programs) dynamic programs and \(scripts.count) scripts")
    }

    static func main() throws {
        dynamicTests()
        let bytes = fixture()
        let image = ELFImage.parse(bytes.span)!
        // Failure on the eighth entropy draw must precede replacing any mappings.
        Platform.world.withLock { $0 = [0, 0, 0, 0, 183, 0] }
        Platform.entropy.withLock { $0 = .max - 7 }
        precondition(Executable.load(bytes.span) == nil)
        precondition(UserSpace.loads.withLock { $0 } == 0)
        precondition(Executable.load(bytes.span)?.start == image.entry)
        precondition(UserSpace.loads.withLock { $0 } == 1)
        precondition(Platform.entropy.withLock { $0 } == 8)
        precondition(image.entry == 0x400114 && image.phdr == 0x400040 && image.phnum == 3)
        let segment = image.segment(at: 2, in: bytes.span)!
        precondition(segment.address == 0x400110 && segment.offset == 272 && segment.flags == 5)
        precondition(segment.fileSize == 32 && segment.memorySize == 48)
        for index in [Int.min, -1, 0, 3, Int.max] {
            precondition(image.segment(at: index, in: bytes.span) == nil)
        }
        let empty = [UInt8]()
        precondition(image.segment(at: 2, in: empty.span) == nil)
        for end in 0..<bytes.count {
            let prefix = Array(bytes.prefix(end))
            precondition(ELFImage.parse(prefix.span) == nil, "accepted truncation at \(end)")
        }

        func reject(_ offset: Int, _ value: UInt64, _ width: Int = 8, line: UInt = #line) {
            var bad = bytes
            bad.put(offset, value, width: width)
            precondition(ELFImage.parse(bad.span) == nil, "accepted malformed ELF", line: line)
        }
        for offset in [0, 4, 5, 6, 7, 16, 18, 20, 52, 54, 56] { reject(offset, 0, 1) }
        reject(16, 3, 2) // ET_DYN
        reject(24, 0x400000) // data
        reject(24, 0x400115) // unaligned instruction
        reject(24, 0x400130) // BSS
        reject(32, .max)
        reject(56, 0xffff, 2)
        reject(table, 2, 4) // PT_DYNAMIC
        reject(table, 3, 4) // PT_INTERP
        reject(table + 16, 0x400048) // AT_PHDR mismatch
        reject(data + 32, 231) // last byte of table not mapped
        reject(data + 40, 273) // overlaps text
        reject(code + 4, 4, 4) // non-executable
        reject(code + 8, .max)
        reject(code + 8, 271) // violates p_align
        reject(code + 8, 273)
        reject(code + 16, UInt64.max - 15)
        reject(code + 32, .max)
        reject(code + 40, 31)
        reject(code + 40, .max)
        reject(code + 48, 3)

        var inferred = bytes
        inferred.put(table, 0)
        precondition(ELFImage.parse(inferred.span)?.phdr == image.phdr)
        inferred.put(code + 48, 1)
        inferred.put(code + 8, 271)
        precondition(ELFImage.parse(inferred.span)?.entry == image.entry)
        var amd64 = bytes
        amd64.put(18, 62, width: 2)
        amd64.put(24, 0x40012f) // single-byte instruction at end of text
        precondition(ELFImage.parse(amd64.span, machine: 62)?.entry == 0x40012f)
        precondition(ELFImage.parse(amd64.span) == nil)
        precondition(ELFImage.parse(bytes.span, machine: 62) == nil)
        amd64.put(24, 0x400130)
        precondition(ELFImage.parse(amd64.span, machine: 62) == nil)
        amd64.put(18, 3, width: 2)
        amd64.put(24, 0x400114)
        precondition(ELFImage.parse(amd64.span, machine: 3) == nil)
        print("ELF parser tests passed")

        // Optional positional arguments are static rescue images or packed worlds.
        for path in CommandLine.arguments.dropFirst() {
            let binary = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
            precondition(binary.count >= 64)
            if binary.starts(with: "SBD1".utf8) {
                testWorld(binary)
                continue
            }
            let machine = UInt16(binary[18]) | UInt16(binary[19]) << 8
            guard let real = ELFImage.parse(binary.span, machine: machine) else {
                fatalError("unsupported static FreeBSD image at \(path)")
            }
            precondition(!real.interpreted && real.base == 0)
            precondition(ELFImage.parse(binary.span, machine: machine == 62 ? 183 : 62) == nil)
            let loads = (0..<real.phnum).compactMap { real.segment(at: $0, in: binary.span) }
            precondition(!loads.isEmpty)
            print("FreeBSD image: \(loads.count) segments, entry 0x\(String(real.entry, radix: 16))")
        }
    }
}
