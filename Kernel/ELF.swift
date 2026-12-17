// Static FreeBSD ELF64 executables only. Decoding bytes individually also
// handles images in unaligned boot buffers without binding them as C structs.
private extension Span where Element == UInt8 {
    func elf16(_ i: Int) -> UInt16 {
        UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }

    func elf32(_ i: Int) -> UInt32 {
        UInt32(elf16(i)) | UInt32(elf16(i + 2)) << 16
    }

    func elf64(_ i: Int) -> UInt64 {
        UInt64(elf32(i)) | UInt64(elf32(i + 4)) << 32
    }
}

struct ELFSegment {
    let offset: UInt64
    let address: UInt64
    let fileSize: UInt64
    let memorySize: UInt64
    let flags: UInt32

    fileprivate init?(_ bytes: Span<UInt8>, at i: Int) {
        guard i >= 0, i <= bytes.count - 56, bytes.elf32(i) == 1 else { return nil } // PT_LOAD
        flags = bytes.elf32(i + 4)
        offset = bytes.elf64(i + 8)
        address = bytes.elf64(i + 16)
        fileSize = bytes.elf64(i + 32)
        memorySize = bytes.elf64(i + 40)
        let alignment = bytes.elf64(i + 48)
        guard fileSize <= memorySize,
              offset <= UInt64(bytes.count), fileSize <= UInt64(bytes.count) - offset,
              memorySize <= UInt64.max - address else { return nil }
        if alignment > 1 {
            let mask = alignment - 1
            guard alignment & mask == 0, address & mask == offset & mask else { return nil }
        }
    }
}

struct ELFImage {
    let entry: UInt64
    let phdr: UInt64
    let phnum: Int
    private let tableOffset: Int

    // Keep the image immutable through the load. The caller owns the policy
    // for user address ranges and page permissions.
    func segment(at index: Int, in bytes: Span<UInt8>) -> ELFSegment? {
        guard index >= 0, index < phnum else { return nil }
        return ELFSegment(bytes, at: tableOffset + index * 56)
    }

    static func parse(_ bytes: Span<UInt8>, machine: UInt16 = 183) -> ELFImage? {
        // AArch64 instructions are fixed-width and aligned. An amd64 entry
        // can start on any byte of an executable mapping.
        let instruction: UInt64
        switch machine {
        case 183: instruction = 4 // EM_AARCH64
        case 62: instruction = 1  // EM_X86_64
        default: return nil
        }
        guard bytes.count >= 64,
              bytes.elf32(0) == 0x464c457f,             // ELF magic
              bytes[4] == 2, bytes[5] == 1, bytes[6] == 1, bytes[7] == 9,
              bytes.elf16(16) == 2, bytes.elf16(18) == machine, // ET_EXEC
              bytes.elf32(20) == 1,
              bytes.elf16(52) == 64, bytes.elf16(54) == 56 else { return nil }

        let entry = bytes.elf64(24)
        let offset = bytes.elf64(32)
        let count = Int(bytes.elf16(56))
        let size = UInt64(count * 56)
        guard entry & (instruction - 1) == 0, count > 0, count != 0xffff,
              offset >= 64, offset & 7 == 0,
              offset <= UInt64(bytes.count), size <= UInt64(bytes.count) - offset else { return nil }

        var end: UInt64 = 0
        var hasEntry = false
        var table: UInt64?
        var declaredTable: UInt64?
        for index in 0..<count {
            let i = Int(offset) + index * 56
            switch bytes.elf32(i) {
            case 1: // PT_LOAD records must be in ascending virtual address order.
                guard let load = ELFSegment(bytes, at: i) else { return nil }
                if load.memorySize == 0 { continue }
                guard load.address >= end else { return nil }
                end = load.address + load.memorySize
                if load.flags & 1 != 0, entry >= load.address, load.fileSize >= instruction,
                   entry - load.address <= load.fileSize - instruction {
                    hasEntry = true
                }
                // AT_PHDR must point at the actual file bytes mapped by a
                // readable segment, including every program header.
                if load.flags & 4 != 0, load.offset <= offset,
                   offset + size <= load.offset + load.fileSize {
                    table = load.address + (offset - load.offset)
                }
            case 2, 3: // PT_DYNAMIC, PT_INTERP
                return nil
            case 6: // PT_PHDR
                guard declaredTable == nil, bytes.elf64(i + 8) == offset,
                      bytes.elf64(i + 32) == size, bytes.elf64(i + 40) == size else { return nil }
                declaredTable = bytes.elf64(i + 16)
            default:
                continue
            }
        }
        guard hasEntry, let table, declaredTable == nil || declaredTable == table else { return nil }
        return ELFImage(entry: entry, phdr: table, phnum: count, tableOffset: Int(offset))
    }
}
