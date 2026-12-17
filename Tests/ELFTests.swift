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

    static func main() throws {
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
