import Foundation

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

    static func main() throws {
        dynamicTests()
        let bytes = fixture()
        let image = ELFImage.parse(bytes.span)!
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

        // Optional positional arguments: arm64 image, then amd64 image.
        for (path, machine) in zip(CommandLine.arguments.dropFirst(), [UInt16(183), 62]) {
            let binary = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
            guard let real = ELFImage.parse(binary.span, machine: machine) else {
                fatalError("unsupported static FreeBSD image at \(path)")
            }
            precondition(ELFImage.parse(binary.span, machine: machine == 62 ? 183 : 62) == nil)
            let loads = (0..<real.phnum).compactMap { real.segment(at: $0, in: binary.span) }
            precondition(!loads.isEmpty)
            print("FreeBSD image: \(loads.count) segments, entry 0x\(String(real.entry, radix: 16))")
        }
    }
}
