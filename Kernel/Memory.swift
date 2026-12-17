// One address space, one core. User pages have a fixed, supervisor-only
// physical alias. Never dereference addresses supplied by the guest directly.
private enum RAM {
    // Only trusted boot regions, validated image offsets and translated user
    // ranges reach these helpers. Spans cannot escape their synchronous use.
    static func read<T>(_ address: UInt64, _ size: Int, _ body: (Span<UInt8>) -> T) -> T {
        let p = unsafe UnsafePointer<UInt8>(bitPattern: UInt(address))!
        let bytes = unsafe UnsafeBufferPointer(start: p, count: size)
        return unsafe body(bytes.span)
    }

    static func edit<T>(_ address: UInt64, _ size: Int,
                        _ body: (inout MutableSpan<UInt8>) -> T) -> T {
        let p = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(address))!
        let bytes = unsafe UnsafeMutableBufferPointer(start: p, count: size)
        var span = unsafe bytes.mutableSpan
        return body(&span)
    }

    static func zero(_ address: UInt64, _ size: UInt64) {
        let p = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(address))!
        unsafe p.initialize(repeating: 0, count: Int(size))
    }

    // Translation table entries are naturally aligned and written as one word.
    static func get(_ address: UInt64) -> UInt64 {
        unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee
    }
    static func set(_ address: UInt64, _ value: UInt64) {
        unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
    }
}

enum Platform {
    static func discover() -> DeviceTree? {
        RAM.read(0x4000_0000, 2 << 20) { DeviceTree.parse($0) }
    }

    static func withRescue<T>(_ body: (Span<UInt8>) -> T) -> T {
        RAM.read(guest_address(), Int(guest_size()), body)
    }
}

enum UserSpace {
    private static let root: UInt64 = 0x4400_0000
    private static let low = root + 4096
    private static let high = low + 4096
    private static let leaves = high + 4096
    private static let pool: UInt64 = 0x4800_0000
    private static let end: UInt64 = 0x0800_0000
    private static let stack = end - (2 << 20)
    private static let block: UInt64 = 2 << 20
    private static let page: UInt64 = 4096
    private static let mask = page - 1

    private static let pxn: UInt64 = 1 << 53
    private static let uxn: UInt64 = 1 << 54
    private static let readOnly: UInt64 = 1 << 7
    private static let user: UInt64 = 1 << 6
    private static let normal: UInt64 = 0x700  // AF, inner shareable
    private static let reserved: UInt64 = 1 << 55 // software bit for PROT_NONE

    static func initialize() {
        RAM.zero(root, leaves - root + (end / block) * page)
        RAM.set(root, low | 3)
        RAM.set(root + 8, high | 3)
        for i in 0..<(end / block) {
            RAM.set(low + i * 8, (leaves + i * page) | 3)
        }
        // Only the validated PL011 device block is visible below kernel RAM.
        RAM.set(low + 8 * (0x0900_0000 / block), 0x0900_0000 | 0x405 | pxn | uxn)
        let start: UInt64 = 0x4000_0000
        for i in 0..<((pool + end - start) / block) {
            let pa = start + i * block
            var pte = pa | normal | 1 | uxn
            if pa < writable_start() { pte |= readOnly }
            if pa != 0x4020_0000 { pte |= pxn }
            RAM.set(high + 8 * i, pte)
        }
        enable_mmu(root)
    }

    private static func slot(_ va: UInt64) -> UInt64 { leaves + va / page * 8 }

    private static func map(_ start: UInt64, _ limit: UInt64, _ prot: UInt64) {
        var va = start
        while va < limit {
            var entry = (pool + va) | normal | pxn | user | 3
            if prot & 4 == 0 { entry |= uxn }
            if prot & 2 == 0 { entry |= readOnly }
            RAM.set(slot(va), prot == 0 ? reserved : entry)
            va += page
        }
    }

    // Restore the original executable for each program. The full range of
    // every page is zeroed first, including the tails outside file data.
    static func load(_ image: ELFImage, _ bytes: Span<UInt8>) -> Bool {
        RAM.zero(leaves, end / block * page)
        flush_tlb()
        for i in 0..<image.phnum {
            guard let segment = image.segment(at: i, in: bytes), segment.memorySize > 0 else { continue }
            let va = segment.address
            let limit = va + segment.memorySize  // parser checked arithmetic
            guard va >= page, limit <= AnonymousMemory.lowerBound,
                  segment.flags == 4 || segment.flags == 5 || segment.flags == 6 else { return false }
            let lo = va & ~mask
            let hi = (limit + mask) & ~mask
            guard RAM.get(slot(lo)) == 0 else { return false }
            RAM.zero(pool + lo, hi - lo)
            let count = Int(segment.fileSize)
            RAM.edit(pool + va, count) { target in
                let start = Int(segment.offset)
                for j in 0..<count { target[j] = bytes[start + j] }
            }
            // Translate ELF PF_X/PF_W/PF_R to FreeBSD PROT_*.
            let prot = 1 | (UInt64(segment.flags) & 2) | (UInt64(segment.flags) & 1) << 2
            map(lo, hi, prot)
        }
        RAM.zero(pool + stack, end - stack)
        map(stack, end, 3)
        flush_tlb()
        sync_code()
        return true
    }

    static func prepare(_ image: ELFImage, _ path: StaticString, _ arg: StaticString?,
                        _ second: StaticString?) -> UInt64? {
        RAM.edit(pool + end - page, Int(page)) { bytes in
            InitialStack.make(&bytes, base: end - page, image: image,
                              program: path, argument: arg, second: second)
        }
    }

    // Only called with a fresh reservation from AnonymousMemory.
    static func populate(_ address: UInt64, _ count: UInt64, _ prot: UInt64) {
        precondition(address >= AnonymousMemory.lowerBound && address < AnonymousMemory.upperBound)
        precondition(count <= AnonymousMemory.upperBound - address)
        let size = (count + mask) & ~mask
        RAM.zero(pool + address, size)
        map(address, address + size, prot)
        flush_tlb()
    }

    static func change(_ address: UInt64, _ count: UInt64, _ prot: UInt64?) -> Bool {
        guard address >= AnonymousMemory.lowerBound, address < AnonymousMemory.upperBound,
              address & mask == 0, count > 0, count <= AnonymousMemory.upperBound - address,
              prot == nil || prot == 0 || prot == 1 || prot == 3 else { return false }
        let limit = (address + count + mask) & ~mask
        var va = address
        while va < limit {
            if RAM.get(slot(va)) == 0 { return false }
            va += page
        }
        RAM.zero(slot(address), (limit - address) / page * 8)
        flush_tlb()
        if let prot {
            map(address, limit, prot)
            flush_tlb()
        }
        return true
    }

    static func accessible(_ va: UInt64, _ count: UInt64, writing: Bool = false) -> Bool {
        guard va < end, count <= end - va else { return false }
        var current = va & ~mask
        while current < va + count {
            let pte = RAM.get(slot(current))
            if pte & (user | 3) != user | 3 || (writing && pte & readOnly != 0) { return false }
            current += page
        }
        return true
    }

    static func read<T>(_ va: UInt64, _ count: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard accessible(va, count) else { return nil }
        return RAM.read(pool + va, Int(count), body)
    }

    static func write(_ va: UInt64, _ count: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard accessible(va, count, writing: true) else { return false }
        RAM.edit(pool + va, Int(count), body)
        return true
    }
}
