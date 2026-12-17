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

    // Boot image and snapshot ranges are disjoint from the active user pool.
    static func copy(from source: UInt64, to destination: UInt64, count: UInt64) {
        let src = unsafe UnsafePointer<UInt8>(bitPattern: UInt(source))!
        let dst = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(destination))!
        unsafe dst.update(from: src, count: Int(count))
    }

    static func copy(_ bytes: Span<UInt8>, to destination: UInt64) {
        guard !bytes.isEmpty else { return }
        // Source length comes from the bounded span. The caller validates
        // that its destination fits in the supervisor alias of user RAM.
        bytes.withUnsafeBufferPointer { source in
            let target = unsafe UnsafeMutablePointer<UInt8>(bitPattern: UInt(destination))!
            unsafe target.update(from: source.baseAddress!, count: bytes.count)
        }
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
    #if arch(x86_64)
    static let machine: UInt16 = 62
    #else
    static let machine: UInt16 = 183
    static func discover() -> DeviceTree? {
        RAM.read(0x4000_0000, 2 << 20) { DeviceTree.parse($0) }
    }

    #endif

    static func withWorld<T>(_ body: (Span<UInt8>) -> T) -> T {
        RAM.read(world_address(), Int(world_size()), body)
    }

    static func withRescue<T>(_ body: (Span<UInt8>) -> T) -> T {
        RAM.read(guest_address(), Int(guest_size()), body)
    }
}

enum UserSpace {
    #if arch(x86_64)
    private static let root: UInt64 = 0x1400_0000
    private static let pool: UInt64 = 0x1800_0000
    #else
    private static let root: UInt64 = 0x4400_0000
    private static let pool: UInt64 = 0x4800_0000
    #endif
    private static let low = root + 4096
    private static let high = low + 4096
    private static let leaves = high + 4096
    private static let end: UInt64 = 0x0800_0000
    private static let stack = end - (2 << 20)
    private static let block: UInt64 = 2 << 20
    private static let page: UInt64 = 4096
    private static let mask = page - 1

    #if arch(x86_64)
    private static let reserved: UInt64 = 1 << 9
    private static let nx: UInt64 = 1 << 63

    static func initialize() {
        // PML4 -> PDPT -> PD. The shared upper levels allow user access,
        // with actual permissions checked by the final page or block.
        RAM.zero(root, leaves - root + (end / block) * page)
        RAM.set(root, low | 7)
        RAM.set(low, high | 7)
        for i in 0..<(end / block) {
            RAM.set(high + i * 8, (leaves + i * page) | 7)
        }
        let start: UInt64 = 0x1000_0000
        for i in (start / block)..<((pool + 2 * end) / block) {
            let pa = i * block
            var pte = pa | 0x81  // supervisor, 2 MiB
            if pa >= writable_start() { pte |= 2 }
            if pa != start { pte |= nx }
            RAM.set(high + 8 * i, pte)
        }
        // The local APIC sits in PDPT slot 3. Only its 4 KiB register page
        // is visible, supervisor-only, NX, PCD + PWT (UC in the default PAT).
        let apic: UInt64 = 0xfee0_0000
        let directory = leaves + (end / block) * page
        let table = directory + page
        RAM.zero(directory, 2 * page)
        RAM.set(low + 3 * 8, directory | 3)
        RAM.set(directory + ((apic / block) & 511) * 8, table | 3)
        RAM.set(table, apic | nx | 0x1b)
        enable_mmu(root)
        initialize_user()
    }

    private static func entry(_ va: UInt64, _ prot: UInt64) -> UInt64 {
        (pool + va) | 5 | (prot & 2) | (prot & 4 == 0 ? nx : 0)
    }

    private static func permits(_ pte: UInt64, writing: Bool) -> Bool {
        pte & 5 == 5 && (!writing || pte & 2 != 0)
    }
    #else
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
        RAM.set(low + 8 * (0x0800_0000 / block), 0x0800_0000 | 0x405 | pxn | uxn)
        RAM.set(low + 8 * (0x0900_0000 / block), 0x0900_0000 | 0x405 | pxn | uxn)
        let start: UInt64 = 0x4000_0000
        for i in 0..<((pool + 2 * end - start) / block) {
            let pa = start + i * block
            var pte = pa | normal | 1 | uxn
            if pa < writable_start() { pte |= readOnly }
            if pa != 0x4020_0000 { pte |= pxn }
            RAM.set(high + 8 * i, pte)
        }
        enable_mmu(root)
    }

    private static func entry(_ va: UInt64, _ prot: UInt64) -> UInt64 {
        var bits = (pool + va) | normal | pxn | user | 3
        if prot & 4 == 0 { bits |= uxn }
        if prot & 2 == 0 { bits |= readOnly }
        return bits
    }

    private static func permits(_ pte: UInt64, writing: Bool) -> Bool {
        pte & (user | 3) == user | 3 && (!writing || pte & readOnly == 0)
    }
    #endif

    private static func slot(_ va: UInt64) -> UInt64 { leaves + va / page * 8 }

    private static func map(_ start: UInt64, _ limit: UInt64, _ prot: UInt64) {
        var va = start
        while va < limit {
            RAM.set(slot(va), prot == 0 ? reserved : entry(va, prot))
            va += page
        }
    }

    // Restore the original executable for each program. The full range of
    // every page is zeroed first, including the tails outside file data.
    static func load(_ image: ELFImage, _ bytes: Span<UInt8>) -> Bool {
        RAM.zero(leaves, end / block * page)
        flush_tlb()
        guard install(image, bytes) else { return false }
        RAM.zero(pool + stack, end - stack)
        map(stack, end, 3)
        flush_tlb()
        sync_code()
        return true
    }

    static func install(_ image: ELFImage, _ bytes: Span<UInt8>) -> Bool {
        for i in 0..<image.phnum {
            guard let segment = image.segment(at: i, in: bytes), segment.memorySize > 0 else { continue }
            let va = segment.address + image.base
            let limit = va + segment.memorySize  // parser checked arithmetic
            guard va >= page, limit <= AnonymousMemory.lowerBound,
                  segment.flags == 4 || segment.flags == 5 || segment.flags == 6 else { return false }
            let lo = va & ~mask
            let hi = (limit + mask) & ~mask
            guard RAM.get(slot(lo)) == 0 else { return false }
            RAM.zero(pool + lo, hi - lo)
            let count = Int(segment.fileSize)
            let start = Int(segment.offset)
            RAM.copy(bytes.extracting(start..<(start + count)), to: pool + va)
            // Translate ELF PF_X/PF_W/PF_R to FreeBSD PROT_*.
            let prot = 1 | (UInt64(segment.flags) & 2) | (UInt64(segment.flags) & 1) << 2
            map(lo, hi, prot)
        }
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

    static func prepare(_ image: ELFImage, _ args: ExecArguments) -> UInt64? {
        RAM.edit(pool + end - page, Int(page)) { bytes in
            InitialStack.make(&bytes, base: end - page, image: image, arguments: args)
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

    // rtld first reserves an address interval with MAP_GUARD, then
    // overlays private file segments and zero-filled BSS using MAP_FIXED.
    static func installMapping(_ address: UInt64, _ count: UInt64, _ prot: UInt64,
                               _ data: Span<UInt8>?, replacing: Bool) -> Bool {
        guard address >= AnonymousMemory.lowerBound, address < AnonymousMemory.upperBound,
              address & mask == 0, count > 0, count <= AnonymousMemory.upperBound - address,
              prot == 1 || prot == 3 || (prot == 5 && data != nil) else { return false }
        let size = (count + mask) & ~mask
        var va = address
        while va < address + size {
            guard RAM.get(slot(va)) == (replacing ? reserved : 0) else { return false }
            va += page
        }
        RAM.zero(pool + address, size)
        if let data {
            RAM.copy(data.extracting(0..<min(Int(size), data.count)), to: pool + address)
        }
        map(address, address + size, prot)
        flush_tlb()
        if prot == 5 { sync_code() }
        return true
    }

    static func change(_ address: UInt64, _ count: UInt64, _ prot: UInt64?) -> Bool {
        guard address >= page, address < AnonymousMemory.upperBound,
              address >= AnonymousMemory.lowerBound || prot == 1,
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
            if !permits(pte, writing: writing) { return false }
            current += page
        }
        return true
    }

    // Each sleeping parent has a 64 MiB snapshot slot. Its first 256 KiB
    // contains the page descriptors. The remainder packs only mapped pages.
    private static let snapshotSize: UInt64 = 64 << 20
    static let maximumDepth: UInt64 = 2
    static let pidMax: UInt64 = 17

    static func saveParent(depth: UInt64) -> Bool {
        guard depth < maximumDepth else { return false }
        let base = pool + end + depth * snapshotSize
        let tableBytes = end / block * page
        RAM.copy(from: leaves, to: base, count: tableBytes)
        var offset = tableBytes
        var va: UInt64 = 0
        while va < end {
            if RAM.get(slot(va)) != 0 {
                guard offset < snapshotSize else { return false }
                RAM.copy(from: pool + va, to: base + offset, count: page)
                offset += page
            }
            va += page
        }
        return true
    }

    static func restoreParent(depth: UInt64) {
        precondition(depth < maximumDepth)
        let base = pool + end + depth * snapshotSize
        let tableBytes = end / block * page
        RAM.zero(leaves, tableBytes)
        flush_tlb()
        RAM.copy(from: base, to: leaves, count: tableBytes)
        var offset = tableBytes
        var va: UInt64 = 0
        while va < end {
            if RAM.get(slot(va)) != 0 {
                precondition(offset < snapshotSize)
                RAM.copy(from: base + offset, to: pool + va, count: page)
                offset += page
            }
            va += page
        }
        flush_tlb()
        sync_code()
    }

    static func clearOnFork(_ va: UInt64, _ count: UInt64) {
        precondition(va >= AnonymousMemory.lowerBound && va < AnonymousMemory.upperBound)
        precondition(count <= AnonymousMemory.upperBound - va)
        RAM.zero(pool + va, (count + mask) & ~mask)
    }

    static func string<T>(_ va: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard va < end else { return nil }
        var count: UInt64 = 0
        while count < page {
            let length = min(page - count, page - ((va + count) & mask))
            guard let found = read(va + count, length, { bytes in
                for i in 0..<bytes.count where bytes[i] == 0 { return i }
                return -1
            }) else { return nil }
            if found >= 0 { return read(va, count + UInt64(found), body) }
            count += length
        }
        return nil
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

extension Span where Element == UInt8 {
    func equals(_ text: String) -> Bool {
        let utf8 = text.utf8Span.span
        guard count == utf8.count else { return false }
        for i in 0..<count where self[i] != utf8[i] { return false }
        return true
    }
}
