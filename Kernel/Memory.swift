// The active address space has a fixed, supervisor-only
// virtual alias. Never dereference addresses supplied by the guest directly.
private enum RAM {
    // Large x86 profiles reuse the frame pool's old identity range
    // for user mappings. Access frame contents via a dedicated supervisor
    // mapping. Table and device physical addresses remain identity mapped.
    static func direct(_ address: UInt64) -> UInt {
        #if arch(x86_64) && PACKAGES && XFCE
        if address >= 0x1800_0000 && address < 0x4000_0000 {
            return UInt(0x1_c000_0000 + address)
        }
        #elseif arch(x86_64) && NATIVE_DISK && !XFCE
        if address >= 0x1800_0000 && address < 0x3c00_0000 {
            return UInt(0x1_c000_0000 + address)
        }
        #endif
        return UInt(address)
    }

    // Only trusted boot regions, validated image offsets and translated user
    // ranges reach these helpers. Spans cannot escape their synchronous use.
    static func read<T>(_ address: UInt64, _ size: Int, _ body: (Span<UInt8>) -> T) -> T {
        let p = unsafe UnsafePointer<UInt8>(bitPattern: direct(address))!
        let bytes = unsafe UnsafeBufferPointer(start: p, count: size)
        return unsafe body(bytes.span)
    }

    static func edit<T>(_ address: UInt64, _ size: Int,
                        _ body: (inout MutableSpan<UInt8>) -> T) -> T {
        let p = unsafe UnsafeMutablePointer<UInt8>(bitPattern: direct(address))!
        let bytes = unsafe UnsafeMutableBufferPointer(start: p, count: size)
        var span = unsafe bytes.mutableSpan
        return body(&span)
    }

    // Physical frame addresses are disjoint from the active user pool.
    static func copy(from source: UInt64, to destination: UInt64, count: UInt64) {
        let src = unsafe UnsafeRawPointer(bitPattern: direct(source))!
        let dst = unsafe UnsafeMutableRawPointer(bitPattern: direct(destination))!
        unsafe dst.copyMemory(from: src, byteCount: Int(count))
    }

    static func copy(_ bytes: Span<UInt8>, to destination: UInt64) {
        guard !bytes.isEmpty else { return }
        // Source length comes from the bounded span. The caller validates
        // that its destination fits in the supervisor alias of user RAM.
        bytes.withUnsafeBufferPointer { source in
            let target = unsafe UnsafeMutableRawPointer(bitPattern: direct(destination))!
            unsafe target.copyMemory(from: source.baseAddress!, byteCount: bytes.count)
        }
    }

    static func zero(_ address: UInt64, _ size: UInt64) {
        let p = unsafe UnsafeMutablePointer<UInt8>(bitPattern: direct(address))!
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

#if PACKAGES && XFCE && hasFeature(Embedded)
// The filesystem table is the sole owner. The v7 window follows the
// resident blocks. Legacy media use an otherwise unused range below
// the DMA area in the dedicated desktop page-table layout.
@safe
struct PackageInodes {
    // Defer geometry-dependent initialization until the table is in BSS.
    // Constructing the surrounding filesystem table as a temporary would
    // otherwise consume the entire kernel stack on the first filesystem call.
    private var buffer = unsafe UnsafeMutableBufferPointer<TemporaryFile>(start: nil, count: 0)
    private(set) var count = 0
    // Persistent metadata beyond the inline window grows in private
    // pages. Volatile slots stay in the original tail of the window.
    private var extraCount = 0
    mutating func initialize() {
        precondition(count == 0)
        #if arch(x86_64)
        let legacy: UInt64 = 0x1460_0000
        #else
        let legacy: UInt64 = 0x4460_0000
        #endif
        let expanded = DataVolume.expanded
        let start = expanded ? PackagePayload.base + UInt64(PackagePayload.size) : legacy
        let end = expanded ? PackagePayload.end : legacy + (10 << 20)
        count = DataVolume.fileCount
        #if NATIVE_DISK
        extraCount = max(0, DataVolume.slots.upperBound - NativeDesktop.inlineLimit)
        #endif
        let n = count - extraCount
        precondition(n * MemoryLayout<TemporaryFile>.stride <= end - start)
        let p = unsafe UnsafeMutablePointer<TemporaryFile>(bitPattern: UInt(start))!
        unsafe p.initialize(repeating: TemporaryFile(), count: n)
        unsafe buffer = UnsafeMutableBufferPointer(start: p, count: n)
    }
    var span: View { View(storage: self) }
    struct View {
        fileprivate let storage: PackageInodes
        subscript(_ i: Int) -> TemporaryFile { storage[i] }
    }
    subscript(_ i: Int) -> TemporaryFile {
        @inline(never) get {
            precondition(i >= 0 && i < count)
            #if NATIVE_DISK
            if i >= NativeDesktop.inlineLimit {
                if i < DataVolume.slots.upperBound { return NativeDesktop.extraFile(i) }
                return unsafe buffer[i - extraCount]
            }
            #endif
            return unsafe buffer[i]
        }
        @inline(never) set {
            precondition(i >= 0 && i < count)
            #if NATIVE_DISK
            if i >= NativeDesktop.inlineLimit {
                if i < DataVolume.slots.upperBound { NativeDesktop.setExtraFile(i, newValue) }
                else { unsafe buffer[i - extraCount] = newValue }
                return
            }
            #endif
            unsafe buffer[i] = newValue
        }
    }
}
#endif

#if PACKAGES
// Each package profile reserves a separate, page-aligned RAM window
// for tmpfs and disk payloads. No file can alias the allocator, page
// tables, another slot or kernel metadata. The disk stores validated
// slot and extent numbers, never physical addresses.
struct PackagePayload {
    #if XFCE
    // The desktop's file cache is disjoint from the image, both
    // physical frame banks and the supervisor aliases.
    #if arch(x86_64) && UEFI_PACKAGES
    // OVMF owns memory just below the PCI hole. The EFI loader reserves
    // the file cache above two high frame banks instead.
    static let base: UInt64 = 6 << 30
    #elseif arch(x86_64)
    static let base: UInt64 = 0x9000_0000
    #else
    static let base: UInt64 = 0xc000_0000
    #endif
    static var size: Int { DataVolume.extentBase + DataVolume.capacity }
    static let end = base + (752 << 20)
    typealias Views<T> = InlineArray<11904, T>
    static func offset(_ index: Int) -> Int {
        if DataVolume.extents.contains(index) {
            return DataVolume.offset(index)
        }
        precondition(index < DataVolume.inlineEnd && !DataVolume.slots.contains(index))
        let slot = index < 32 ? index : index - DataVolume.slots.count
        return slot << 17
    }

    static func index(at offset: Int) -> Int {
        if offset >= DataVolume.extentBase {
            return DataVolume.extents.lowerBound + (offset - DataVolume.extentBase) / DataVolume.extentBytes
        }
        let slot = offset >> 17
        return slot < 32 ? slot : slot + DataVolume.slots.count
    }

    func move(_ source: Int, to destination: Int, size: Int) {
        if size == 0 { return }
        let src = DataVolume.offset(DataVolume.fileCount + source)
        let dst = DataVolume.offset(DataVolume.fileCount + destination)
        precondition(size > 0 && size <= Self.size - max(src, dst))
        // RAM.copy uses the freestanding, overlap-safe memmove.
        RAM.copy(from: Self.base + UInt64(src), to: Self.base + UInt64(dst), count: UInt64(size))
    }

    func clear(_ range: Range<Int>) {
        precondition(range.lowerBound >= 0 && range.upperBound <= Self.size)
        RAM.zero(Self.base + UInt64(range.lowerBound), UInt64(range.count))
    }

    func store(_ data: Span<UInt8>, at offset: Int) {
        precondition(offset >= 0 && offset <= Self.size && data.count <= Self.size - offset)
        RAM.copy(data, to: Self.base + UInt64(offset))
    }
    #else
    typealias Views<T> = InlineArray<160, T>
    static func index(at offset: Int) -> Int {
        offset < 2 << 20 ? offset >> 16 : 32 + (offset - (2 << 20)) / DataVolume.slotBytes
    }
    #if arch(x86_64)
    static let base: UInt64 = 0x3000_0000
    #else
    static let base: UInt64 = 0x6800_0000
    #endif
    static let size = 130 << 20
    static func offset(_ index: Int) -> Int {
        DataVolume.slots.contains(index) ? DataVolume.offset(index) : index << 16
    }
    static let end = base + UInt64(size)
    #endif

    subscript(_ offset: Int) -> UInt8 {
        get {
            precondition(offset >= 0 && offset < Self.size)
            return RAM.read(Self.base + UInt64(offset), 1) { $0[0] }
        }
        set {
            precondition(offset >= 0 && offset < Self.size)
            RAM.edit(Self.base + UInt64(offset), 1) { $0[0] = newValue }
        }
    }

    func withBytes<T>(_ range: Range<Int>, _ body: (Span<UInt8>) -> T) -> T {
        precondition(range.lowerBound >= 0 && range.upperBound <= Self.size)
        return RAM.read(Self.base + UInt64(range.lowerBound), range.count, body)
    }
}
#endif

enum Platform {
    #if arch(x86_64)
    static let machine: UInt16 = 62
    static let firmwareMemory = firmware_memory()
    static var virtual: Bool { x86_tcg_features() != 0 }
    #else
    static let machine: UInt16 = 183
    // A lazy static initializer emits exclusive loads. HVF cannot execute
    // them before the MMU maps kernel data as normal memory. Parse once
    // on the boot CPU and retain only validated firmware information.
    nonisolated(unsafe) private static var detected: DeviceTree?
    static var firmwareMemory: UInt64 { unsafe detected?.ramSize ?? 0 }
    #if NATIVE_DISK && !XFCE
    static var usbConfig: UInt64? { unsafe detected?.pciConfig(BootIdentity.usbSelector) }
    #endif
    static var virtual: Bool { unsafe detected?.virtual == true }
    static func discover() -> DeviceTree? {
        let hardware = RAM.read(0x4000_0000, 2 << 20) { DeviceTree.parse($0) }
        unsafe detected = hardware
        return hardware
    }

    #endif

    // Only full-base images arrange this read-only region.
    // Read a fixed-size prefix first. The image decoder validates its own
    // magic, architecture, directory tables and each requested file range.
    #if arch(x86_64) && XFCE && PACKAGES
    fileprivate static let imageStart: UInt64 = 0x4800_0000
    #elseif arch(x86_64)
    fileprivate static let imageStart: UInt64 = 0x4000_0000
    #else
    fileprivate static let imageStart: UInt64 = 0x8000_0000
    #endif
    // A native console uses the next 512 MiB for mutable frames. Never
    // retain a temporary executable buffer as an immutable image page.
    #if NATIVE_DISK && !XFCE
    static let imageWindow = 256 << 20
    #else
    static let imageWindow = 1 << 30
    #endif
    fileprivate static var imageEnd: UInt64 { imageStart + UInt64(imageWindow) }

    fileprivate static func inImage(_ pa: UInt64) -> Bool {
        pa >= imageStart && pa < imageEnd
    }

    static func withBase<T>(_ body: (Span<UInt8>) -> T) -> T {
        #if FULL_BASE
        let address = imageStart
        let size = Int(RAM.get(address + 8) & 0xffff_ffff)
        guard size >= 24 && size <= imageWindow else { return body(Span()) }
        return RAM.read(address, size, body)
        #else
        return body(Span())
        #endif
    }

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
    private static let scratch = high + 4096
    private static let stackTop: UInt64 = 0x0800_0000
    static var psStrings: UInt64 { stackTop - 32 } // InitialStack.make, AT_PS_STRINGS
    static let trampoline: UInt64 = 0x0700_0000
    static let end = max(stackTop, AnonymousMemory.upperBound)
    private static let block: UInt64 = 2 << 20
    private static let page: UInt64 = 4096
    private static let mask = page - 1

    #if NATIVE_DISK && !XFCE
    // Private controller register pages in the supervisor-only MMIO hole.
    // The USB DMA ring is separate, in the coherent VirtioDMA reservation.
    #if arch(x86_64)
    static let usbWindow: UInt64 = 0xc440_0000
    #else
    static let usbWindow: UInt64 = 0x0820_0000
    #endif
    private static func mapUSB(_ directory: UInt64) {
        let bar = unsafe BootIdentity.usbBar
        guard bar >= 0x1000_0000, bar < 1 << 48, bar & mask == 0 else { return }
        let leaf = scratch + 38 * page
        let slot = directory + ((usbWindow / block) & 511) * 8
        precondition(leaf + page <= current && RAM.get(slot) == 0)
        RAM.zero(leaf, page)
        #if arch(x86_64)
        let flags = nx | 0x1b
        #else
        let flags = pxn | uxn | 0x407
        guard let config = Platform.usbConfig else { return }
        RAM.set(leaf + 4 * 8, config | flags)
        #endif
        let pages: UInt64 = (unsafe BootIdentity.usbSelector) & 0x10000 == 0 ? 4 : 1
        for i in 0..<pages { RAM.set(leaf + i * 8, (bar + i * page) | flags) }
        RAM.set(slot, leaf | 3)
    }
    #endif

    #if arch(x86_64)
    private static let nx: UInt64 = 1 << 63

    #if NATIVE_DISK && VIRTIO
    static func bootStorage() -> IntelDiskPath? {
        RAM.read(0x1600_6000, 128) { IntelDiskPath($0) }
    }

    #if NETWORK && !XFCE
    // An E1000 has a 128 KiB BAR0. Only the first six pages contain
    // registers we use. They occupy a private UC/NX window immediately
    // after the storage slot in the supervisor-only APIC directory.
    static func mapEthernet(_ bar: UInt32) -> UInt64? {
        guard bar >= 0x8000_0000, bar < 0xfec0_0000, bar & 0x1ffff == 0 else { return nil }
        let window = IntelDiskPath.window + block
        let leaf: UInt64 = 0x1600_8000
        let slot = scratch + ((window / block) & 511) * 8
        guard RAM.get(slot) == 0 else { return nil }
        RAM.zero(leaf, page)
        for i in UInt64(0)..<6 { RAM.set(leaf + i * 8, (UInt64(bar) + i * page) | nx | 0x1b) }
        RAM.set(slot, leaf | nx | 3)
        flush_tlb()
        return window
    }
    #endif

    // One supervisor-only UC/NX leaf table follows the bootstrap handoff.
    // Share the LAPIC directory, beyond the optional 64 MiB GOP window.
    private static func mapStorage(_ directory: UInt64) {
        guard let path = bootStorage(), path.transport != .virtio else { return }
        let base = path.address & ~mask
        let pages = (min(path.length, 256 << 10) + (path.address & mask) + mask) / page
        let leaf: UInt64 = 0x1600_7000
        let slot = directory + ((IntelDiskPath.window / block) & 511) * 8
        precondition(pages <= 512 && RAM.get(slot) == 0)
        RAM.zero(leaf, page)
        for i in 0..<pages { RAM.set(leaf + i * 8, (base + i * page) | nx | 0x1b) }
        RAM.set(slot, leaf | nx | 3)
    }
    #endif

    static func initialize() {
        // PML4 -> PDPT -> PD. The shared upper levels allow user access,
        // with actual permissions checked by the final page or block.
        RAM.zero(root, scratch - root)
        RAM.set(root, low | 7)
        RAM.set(low, high | 7)
        let start: UInt64 = 0x1000_0000
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        let identityEnd = pool
        #else
        let identityEnd = poolEnd
        #endif
        for i in (start / block)..<(identityEnd / block) {
            let pa = i * block
            var pte = pa | 0x81  // supervisor, 2 MiB
            if pa >= writable_start() { pte |= 2 }
            if pa != start { pte |= nx }
            RAM.set(high + 8 * i, pte)
        }
        #if PACKAGES && !XFCE
        precondition(poolEnd <= PackagePayload.base && PackagePayload.end <= Platform.imageStart)
        for i in (PackagePayload.base / block)..<(PackagePayload.end / block) {
            RAM.set(high + 8 * i, i * block | nx | 0x83)
        }
        #endif
        RAM.zero(aliasDirectory, page)
        #if PACKAGES && XFCE
        precondition(pool == AnonymousMemory.highStart && poolEnd == Platform.imageStart)
        precondition(tables + tableBytes * 2 * fixedSlots <= 0x9000_0000)
        precondition(end + tableBytes * 2 * (pidMax - fixedSlots) <= poolEnd)
        let storage = scratch + 4 * page
        let lowFrames = scratch + 5 * page
        let upperFrames = scratch + 6 * page
        #if UEFI_PACKAGES
        let banks: UInt64 = 2
        #else
        let banks = RAM.get(0x5000)
        #endif
        unsafe frames.configure(upperGiB: banks)
        precondition(upperFrames + banks * page <= sparseDirectory)
        RAM.zero(storage, (2 + banks) * page)
        for bank in 0..<banks {
            let directory = upperFrames + bank * page
            let start = upperPool + (bank << 30)
            RAM.set(low + (start >> 30) * 8, directory | 3 | nx)
            for i in 0..<UInt64(512) {
                RAM.set(directory + 8 * i, (start + i * block) | nx | 0x83)
            }
        }
        RAM.set(low + 2 * 8, storage | 3 | nx)
        RAM.set(low + 7 * 8, lowFrames | 3 | nx)
        #if UEFI_PACKAGES
        let lowEnd: UInt64 = 0x9000_0000
        let cache = upperFrames + banks * page
        precondition(cache + page <= sparseDirectory && upperPool + (banks << 30) == PackagePayload.base)
        precondition(PackagePayload.end <= 7 << 30)
        RAM.zero(cache, page)
        RAM.set(low + 6 * 8, cache | 3 | nx)
        for i in (PackagePayload.base / block)..<(PackagePayload.end / block) {
            RAM.set(cache + 8 * (i & 511), i * block | nx | 0x83)
        }
        #else
        let lowEnd = PackagePayload.end
        precondition(PackagePayload.base == 0x9000_0000 && lowEnd <= 0xc000_0000)
        #endif
        for i in (tables / block)..<(lowEnd / block) {
            RAM.set(storage + 8 * (i & 511), i * block | nx | 0x83)
        }
        // The first 640 MiB of frames need the alternate supervisor
        // view. The remaining 128 MiB have a direct identity mapping.
        for i in (pool / block)..<(end / block) {
            RAM.set(lowFrames + 8 * i, i * block | nx | 0x83)
        }
        let volume = scratch + 2 * page
        RAM.set(low + 8, volume | 3 | nx)
        precondition(tables == Platform.imageStart + (1 << 30))
        for i in (end / block)..<(tables / block) {
            let directory = i < 1024 ? volume : storage
            let flags: UInt64 = i * block < poolEnd ? 0x83 : 0x81
            RAM.set(directory + 8 * (i & 511), i * block | flags | nx)
        }
        #elseif NATIVE_DISK && !XFCE
        // User VAs overlap the frame pool. Keep all frame access in a
        // supervisor-only PDPT slot, leaving page tables identity mapped.
        precondition(pool == AnonymousMemory.highStart && poolEnd == 0x3c00_0000)
        // The optional GOP framebuffer uses scratch pages [4, 36).
        let lowFrames = scratch + 36 * page
        precondition(lowFrames + page <= current)
        RAM.zero(lowFrames, page)
        RAM.set(low + 7 * 8, lowFrames | 3 | nx)
        for i in (pool / block)..<(poolEnd / block) {
            RAM.set(lowFrames + 8 * i, i * block | nx | 0x83)
        }
        // Upper process slots borrow frames above the user VA ceiling.
        // Their PTEs need a supervisor-only identity mapping too.
        for i in (end / block)..<(Platform.imageStart / block) {
            RAM.set(high + 8 * i, i * block | nx | 0x83)
        }
        #endif
        RAM.set(low + (alias >> 30) * 8, aliasDirectory | 3 | nx)
        // The local APIC sits in PDPT slot 3. Only its 4 KiB register page
        // is visible, supervisor-only, NX, PCD + PWT (UC in the default PAT).
        let apic: UInt64 = 0xfee0_0000
        let directory = scratch
        let table = directory + page
        RAM.zero(directory, 2 * page)
        RAM.set(low + 3 * 8, directory | 3)
        RAM.set(directory + ((apic / block) & 511) * 8, table | 3)
        RAM.set(table, apic | nx | 0x1b)
        #if NATIVE_DISK && VIRTIO
        mapStorage(directory)
        #if !XFCE
        mapUSB(directory)
        #endif
        #endif
        #if FULL_BASE && !(XFCE && PACKAGES)
        let volume = table + page
        #if NATIVE_DISK && !XFCE
        RAM.zero(volume, page)
        RAM.set(low + 8, volume | 3 | nx)
        // The optional extension may cross into PDPT slot 2. Keep
        // scratch pages [4, 36) for GOP and page 36 for low frames.
        let extensionTable = scratch + 37 * page
        RAM.zero(extensionTable, page)
        RAM.set(low + 16, extensionTable | 3 | nx)
        for i in 0..<(UInt64(contiguousPages) * page / block) {
            let pa = upperPool + i * block
            let directory = pa < 2 << 30 ? volume : extensionTable
            RAM.set(directory + ((pa / block) & 511) * 8, pa | 0x83 | nx)
        }
        // Slot 3 is MMIO. Map only the EFI-owned high pages in slots
        // 4 and 5. Scratch page 38 belongs to the USB controller.
        let highBlocks = UInt64(highPages) * page / block
        for bank in 0..<((highBlocks + 511) / 512) {
            let directory = scratch + (39 + bank) * page
            precondition(directory + page <= current)
            RAM.zero(directory, page)
            RAM.set(low + (4 + bank) * 8, directory | 3 | nx)
            for i in 0..<min(512, highBlocks - bank * 512) {
                let pa = highRAM + (bank * 512 + i) * block
                RAM.set(directory + i * 8, pa | 0x83 | nx)
            }
        }
        #else
        RAM.set(low + 8, volume | 1)
        #endif
        #if NATIVE_ROOT
        // Match the UEFI reservation. The manifest lives in kernel
        // rodata and is accessible even before mapping the login files.
        let size = Platform.withWorld { BaseImage.nativeSize($0) }
        precondition(size >= 24 && size <= Platform.imageWindow)
        let blocks = (UInt64(size) + block - 1) / block
        #else
        let blocks: UInt64 = 512
        #endif
        for i in 0..<blocks {
            RAM.set(volume + i * 8, (0x4000_0000 + i * block) | 0x81 | nx)
        }
        #endif
        #if XFCE && PACKAGES
        setupSparse()
        #endif
        #if (!GRAPHICS && !XFCE) || GOP
        // BootConsole is in the loader's low-memory reservation. Map only
        // the visible GOP pages in the first 64 MiB of the APIC directory.
        // As with the LAPIC, all levels are supervisor-only, NX and the
        // leaves select uncached memory with PCD + PWT.
        let console = firmware_console()
        let framebuffer = console == 0 ? 0 : RAM.get(console + 8)
        if framebuffer != 0 {
            let bytes = RAM.get(console + 24) * RAM.get(console + 32) * 4
            let pages = (bytes + mask) / page
            let first = scratch + 4 * page
            precondition(bytes <= 64 << 20 && first + 32 * page <= current)
            precondition(VideoConsole.window == 3 << 30 && framebuffer & mask == 0)
            for i in 0..<((pages + 511) / 512) {
                let leaf = first + i * page
                RAM.zero(leaf, page)
                RAM.set(directory + i * 8, leaf | nx | 3)
            }
            for i in 0..<pages {
                RAM.set(first + i * 8, (framebuffer + i * page) | nx | 0x1b)
            }
        }
        #endif
        enable_mmu(root)
        #if (!GRAPHICS && !XFCE) || GOP
        if framebuffer != 0 {
            VideoConsole.start(physical: framebuffer, width: Int(RAM.get(console + 16)), height: Int(RAM.get(console + 24)),
                               stride: Int(RAM.get(console + 32)), flags: RAM.get(console))
        }
        #endif
        initializeTables()
        initialize_user()
    }

    private static func entry(_ pa: UInt64, _ prot: UInt64) -> UInt64 {
        pa | 5 | (prot & 2) | (prot & 4 == 0 ? nx : 0)
    }

    private static let user: UInt64 = 4

    private static func permits(_ pte: UInt64, writing: Bool) -> Bool {
        (pte & 5 == 5 || pendingZero(pte)) && (!writing || pte & 2 != 0)
    }
    #else
    private static let pxn: UInt64 = 1 << 53
    private static let uxn: UInt64 = 1 << 54
    private static let readOnly: UInt64 = 1 << 7
    private static let user: UInt64 = 1 << 6
    private static let normal: UInt64 = 0x700  // AF, inner shareable

    static func initialize(upperGiB: UInt64 = 1) {
        RAM.zero(root, scratch - root)
        RAM.set(root, low | 3)
        RAM.set(root + 8, high | 3)
        #if FULL_BASE
        #if NATIVE_DISK && !XFCE
        // Split L1 slot 2. The EFI loader reserves the entire GiB.
        let volume = scratch
        RAM.zero(volume, page)
        RAM.set(root + 16, volume | 3)
        let extensionTable = scratch + 2 * page
        RAM.zero(extensionTable, page)
        RAM.set(root + 24, extensionTable | 3)
        for i in 0..<((UInt64(Platform.imageWindow) + UInt64(contiguousPages) * page) / block) {
            let pa = Platform.imageStart + i * block
            let flags = pa < upperPool ? readOnly : 0
            let directory = i < 512 ? volume : extensionTable
            RAM.set(directory + (i & 511) * 8, pa | normal | 1 | pxn | uxn | flags)
        }
        // L1 slots 4 and 5 cover the second EFI allocation. Do not
        // extend the preceding mapping through a firmware-owned gap.
        let blocks = UInt64(highPages) * page / block
        for bank in 0..<((blocks + 511) / 512) {
            let directory = scratch + (3 + bank) * page
            RAM.zero(directory, page)
            RAM.set(root + (4 + bank) * 8, directory | 3)
            for i in 0..<min(512, blocks - bank * 512) {
                let pa = highRAM + (bank * 512 + i) * block
                RAM.set(directory + i * 8, pa | normal | 1 | pxn | uxn)
            }
        }
        #else
        RAM.set(root + 16, 0x8000_0000 | normal | 1 | pxn | uxn | readOnly)
        #endif
        #endif
        // PL011, PL031, GIC and optional virtio device windows, EL1 only.
        #if VIRTIO || GRAPHICS
        RAM.set(low + 8 * (0x0a00_0000 / block), 0x0a00_0000 | 0x405 | pxn | uxn)
        #endif
        RAM.set(low + 8 * (0x0800_0000 / block), 0x0800_0000 | 0x405 | pxn | uxn)
        RAM.set(low + 8 * (0x0900_0000 / block), 0x0900_0000 | 0x405 | pxn | uxn)
        let start: UInt64 = 0x4000_0000
        #if NATIVE_DISK && !XFCE
        mapUSB(low)
        let identityEnd = Platform.imageStart
        RAM.zero(aliasDirectory, page)
        RAM.set(root + (alias >> 30) * 8, aliasDirectory | 3)
        #else
        let identityEnd = poolEnd
        #endif
        for i in 0..<((identityEnd - start) / block) {
            let pa = start + i * block
            var pte = pa | normal | 1 | uxn
            if pa < writable_start() { pte |= readOnly }
            if pa != 0x4020_0000 { pte |= pxn }
            RAM.set(high + 8 * i, pte)
        }
        #if PACKAGES && XFCE
        precondition(PackagePayload.base == 0xc000_0000 && PackagePayload.end <= tables)
        let tableLimit = tables + 2 * tableBytes * pidMax
        precondition(tableLimit <= 0x1_0000_0000)
        RAM.zero(scratch, 2 * page)
        RAM.set(root + 24, scratch | 3)
        for bank in 0..<upperGiB {
            let start = upperPool + (bank << 30)
            RAM.set(root + (start >> 30) * 8, start | normal | 1 | pxn | uxn)
        }
        RAM.set(root + (alias >> 30) * 8, aliasDirectory | 3)
        for i in (PackagePayload.base / block)..<(tableLimit / block) {
            RAM.set(scratch + 8 * (i & 511), i * block | normal | 1 | pxn | uxn)
        }
        #elseif PACKAGES
        precondition(alias + end <= PackagePayload.base && PackagePayload.end <= Platform.imageStart)
        for i in (PackagePayload.base / block)..<(PackagePayload.end / block) {
            RAM.set(high + 8 * (i & 511), i * block | normal | 1 | pxn | uxn)
        }
        #endif
        #if XFCE && PACKAGES
        setupSparse()
        #endif
        enable_mmu(root)
        #if XFCE && PACKAGES
        // Swift static initialization uses exclusive loads. They require
        // normal memory attributes, available only after enabling the MMU.
        unsafe frames.configure(upperGiB: upperGiB)
        #endif
        initializeTables()
    }

    private static func entry(_ pa: UInt64, _ prot: UInt64) -> UInt64 {
        // nG distinguishes simultaneous user mappings under different ASIDs.
        var bits = pa | normal | pxn | user | (1 << 11) | 3
        if prot & 4 == 0 { bits |= uxn }
        if prot & 2 == 0 { bits |= readOnly }
        return bits
    }

    private static func permits(_ pte: UInt64, writing: Bool) -> Bool {
        (pte & (user | 3) == user | 3 || pendingZero(pte)) && (!writing || pte & readOnly == 0)
    }
    #endif

    // Each process owns two sets of leaf tables. User mode sees the requested
    // protections. The supervisor alias is always NX and never user accessible.
    // The upper levels, kernel and direct physical mapping remain resident.
    static let pidMax = ProcessCapacity.count
    #if XFCE && PACKAGES
    private static let upperPool: UInt64 = 4 << 30
    private static var upperCount: Int { FrameAllocator.highCount }
    private static let poolEnd = pool + (768 << 20)
    #elseif NATIVE_DISK && !XFCE
    private static var upperPool: UInt64 { Platform.imageEnd }
    private static let highRAM: UInt64 = 4 << 30
    private static var highPages: Int { Int(unsafe BootIdentity.highFrames) }
    private static var contiguousPages: Int { upperCount - highPages }
    private static var upperCount: Int { FrameAllocator.highCount }
    private static let poolEnd = pool + (576 << 20)
    #else
    private static let upperCount = 0
    private static let poolEnd = pool + UInt64(FrameAllocator.capacity) * page
    #endif
    #if XFCE && PACKAGES
    // Leave slots 4 through 7 for upper RAM and the amd64 low frame alias.
    // Place both supervisor views beyond all guest reservations.
    private static let alias: UInt64 = 128 << 30
    private static let fixedSlots: UInt64 = 32
    #if arch(x86_64)
    private static let tables: UInt64 = 0x8800_0000
    private static let aliasDirectory = scratch + 3 * page
    #else
    private static let tables: UInt64 = 0xf000_0000
    private static let aliasDirectory = scratch + page
    #endif
    #elseif NATIVE_DISK && !XFCE
    // Keep the active alias above both native RAM banks on either CPU.
    private static let alias: UInt64 = 6 << 30
    #if arch(x86_64)
    private static let aliasDirectory = scratch + 3 * page
    #else
    private static let aliasDirectory = scratch + page
    #endif
    #elseif arch(x86_64)
    // Place this virtual view in its own PDPT slot, between the read-only
    // base image (slot 1) and the local APIC (slot 3). It consumes no RAM.
    private static let alias: UInt64 = 0x8000_0000
    private static let aliasDirectory = scratch + 3 * page
    #else
    private static let alias = poolEnd
    #endif
    private static let tableBytes = end / block * page
    #if NATIVE_DISK && !XFCE
    private static let tables = poolEnd
    // Keep boot's 64 MiB reservation. A process beyond the 20 fixed
    // pairs borrows 3 MiB of frames until its address space is released.
    private static let fixedSlots: UInt64 = 20
    #elseif !XFCE || !PACKAGES
    private static let tables = root + (2 << 20)
    // The first 17 slots fit below virtio DMA. Leave [root+20, root+32)
    // MiB for DMA and [root+32, root+33) for UEFI bootstrap page tables.
    // Additional pairs end just before the firmware map at root+48 MiB.
    private static let firstSlots: UInt64 = 17
    private static let extraTables = root + (33 << 20)
    #endif
    private static let current = root + (1 << 20)
    // A dedicated page between the current-root word and the leaf
    // tables. Neither the user nor its supervisor alias can write it.
    private static let zeroPage = current + page
    #if GOP
    // A PCI display BAR can sit above the RAM banks. Keep all 48 physical
    // bits checked by the EFI loader across fork, mprotect and munmap.
    private static let addressMask: UInt64 = 0x0000_ffff_ffff_f000
    #else
    private static let addressMask: UInt64 = 0x1_ffff_f000
    #endif
    // A window owns the upper tables for BOTH user and supervisor views.
    // The boot root doubles as the idle root. Its user region is only
    // accessed on CPU 0. Each CPU (including CPU 0 when it runs a different
    // process) has a private root for a job. The hardware register selects
    // the window even after a trap. No global "current process" is read.
    private struct Window {
        static let start = root + 168 * page
        static let stride = 4 * page
        let address: UInt64

        init(_ address: UInt64) { self.address = address }

        static func worker(_ cpu: Int) -> Self {
            precondition(cpu >= 0 && cpu < 4)
            return Self(start + UInt64(cpu) * stride)
        }

        var cpu: UInt64 {
            precondition(address >= Self.start && address < Self.start + 4 * Self.stride)
            return (address - Self.start) / Self.stride
        }

        var metadata: UInt64 { address == root ? current : current + 2048 + cpu * 64 }
        var table: UInt64 { RAM.get(metadata) }
        var user: UInt64 {
            #if arch(x86_64)
            address + 2 * page
            #else
            address + page
            #endif
        }
        var supervisor: UInt64 {
            #if arch(arm64) && !(XFCE && PACKAGES) && !(NATIVE_DISK && !XFCE)
            // The ordinary arm64 alias is in the same L2 as kernel RAM.
            return address + 2 * page + 8 * ((alias / block) & 511)
            #else
            return address == root ? aliasDirectory : address + 3 * page
            #endif
        }
        #if XFCE && PACKAGES
        // Package profiles relocate low PTEs. The private L2/PD banks fit
        // after the guard maps and before the legacy inode area at +6 MiB.
        static let sparseStart = root + (7 << 19)
        var sparse: UInt64 {
            address == root ? sparseDirectory : Self.sparseStart + cpu * (2 * sparseDirectories * page)
        }
        #endif

        func prepare() {
            precondition(address != root)
            // Copy identity mappings, devices, stacks and the supervisor
            // gap. Only the user and alias directories are private.
            RAM.copy(from: root, to: address, count: 3 * page)
            // An otherwise unused tail must contain no valid descriptors.
            RAM.zero(address + 3 * page, page)
            #if arch(x86_64)
            let top = address + page
            RAM.set(address, top | 7)
            RAM.set(top, user | 7)
            RAM.set(top + (alias >> 30) * 8, supervisor | 3 | nx)
            #else
            let top = address
            RAM.set(top, user | 3)
            #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
            RAM.set(top + (alias >> 30) * 8, supervisor | 3)
            #else
            RAM.set(top + 8, (address + 2 * page) | 3)
            #endif
            #endif
            #if XFCE && PACKAGES
            RAM.zero(sparse, 2 * sparseDirectories * page)
            installSparseDirectories(top: top, at: sparse)
            #endif
            RAM.set(metadata, 0)
        }
    }

    private static var installed: Window { Window(smp_vm_root() & addressMask) }
    private static var leaves: UInt64 { installed.table }

    #if arch(arm64)
    // ARM64_GUARD_PAGE is a property of a virtual range, independent of
    // its backing frame and current protection. Keep a per-process bitmap
    // before the leaf tables, including unmapped and inaccessible pages.
    private static let guardedPage: UInt64 = 1 << 50 // ATTR_S1_GP
    private static let guardBytes = end / page / 8
    private static let guardMaps = zeroPage + page
    private static var guardMap: UInt64 { RAM.get(installed.metadata + 8) }

    private static func guardBase(_ index: Int) -> UInt64 {
        precondition(index >= 0 && index < pidMax)
        return guardMaps + UInt64(index) * guardBytes
    }

    private static func guardWord(_ leaf: UInt64) -> (UInt64, UInt64) {
        #if XFCE && PACKAGES
        if leaf >= pairStart && leaf < pairPool {
            let i = (leaf & mask) / 8
            return (node(leaf) + 24 + i / 64 * 8, UInt64(1) << (i & 63))
        }
        #endif
        precondition(leaf >= leaves && leaf - leaves < tableBytes)
        let i = (leaf - leaves) / 8
        return (guardMap + i / 64 * 8, UInt64(1) << (i & 63))
    }

    private static func clearGuard(_ leaf: UInt64) {
        let (word, bit) = guardWord(leaf)
        let bits = RAM.get(word)
        if bits & bit != 0 { RAM.set(word, bits & ~bit) }
    }

    static func guardBranches(_ address: UInt64, _ count: UInt64) -> ResultCode {
        if count == 0 { return .value(0) }
        guard inTables(address, count) else { return .error(22) }
        // As in FreeBSD pmap_bti_set(), validate even on CPUs without BTI.
        guard arm64_has_bti() != 0 else { return .value(0) }
        let limit = (address + count + mask) & ~mask
        var va = address & ~mask
        while va < limit {
            let (word, bit) = guardWord(slot(va))
            RAM.set(word, RAM.get(word) | bit)
            let leaf = slot(va), bits = RAM.get(leaf)
            if permits(bits, writing: false) && bits & uxn == 0 {
                RAM.set(leaf, bits | guardedPage)
            }
            va += page
        }
        flush_tlb()
        return .value(0)
    }
    #endif

    private static func mappedEntry(_ leaf: UInt64, _ pa: UInt64, _ prot: UInt64) -> UInt64 {
        if prot == 0 { return UserPage.inaccessible }
        let bits = entry(pa, prot)
        #if GOP
        // Match the PCD/PWT attributes of the permanent console window,
        // including when userspace restores protection after PROT_NONE.
        if RAM.get(leaf + tableBytes) & (video | 1) == video { return bits | 0x18 }
        #endif
        #if arch(arm64)
        if prot & 4 != 0 {
            // Cloning copies executable PTEs directly. Only active mappings
            // can receive execute permission through bind or mprotect.
            let (word, bit) = guardWord(leaf)
            if RAM.get(word) & bit != 0 { return bits | guardedPage }
        }
        #endif
        return bits
    }

    // Only the kernel's serialized address-space operations allocate frames.
    // IRQ handlers do not call into the VM, and no operation here yields.
    nonisolated(unsafe) private static var frames = FrameAllocator()
    static var free: Int { unsafe frames.free }
    static var frameUsage: FrameAllocator.Usage { unsafe frames.usage }
    #if VM_CHECKS
    static var availableFrames: Int { free }
    #endif

    private static func initializeTables() {
        #if XFCE && PACKAGES
        precondition(end == 1 << 30 && tables >= Platform.imageStart + (1 << 30))
        RAM.zero(current, page)
        setupPairs()
        #elseif NATIVE_DISK && !XFCE
        precondition(contiguousPages >= 131072 && contiguousPages <= 393216 && contiguousPages % 32768 == 0)
        precondition(upperPool + UInt64(contiguousPages) * page <= Platform.imageStart + (2 << 30))
        precondition(upperCount <= 655360 && highRAM + UInt64(highPages) * page <= alias)
        precondition(end + 2 * tableBytes * (pidMax - fixedSlots) <= poolEnd)
        precondition(tables + 2 * tableBytes * fixedSlots <= Platform.imageStart)
        precondition(boundWord(base(Int(pidMax) - 1)) + 8 <= current + 2048)
        RAM.zero(current, page)
        #else
        #if VIRTIO
        precondition(tables + 2 * tableBytes * firstSlots <= VirtioDMA.storage)
        precondition(VirtioDMA.entropy + (4 << 20) <= extraTables)
        #endif
        precondition(extraTables + 2 * tableBytes * (pidMax - firstSlots) <= root + (48 << 20))
        #endif
        precondition(root + (48 << 20) <= pool)
        precondition(poolEnd <= Platform.imageStart)
        precondition(alias + end <= Platform.imageStart || alias >= Platform.imageStart + (1 << 30))
        for i in 0..<Int(pidMax) where hasTables(base(i)) { RAM.zero(base(i), 2 * tableBytes) }
        RAM.zero(zeroPage, page)
        #if arch(arm64)
        precondition(guardMaps + pidMax * guardBytes <= min(tables, root + (4 << 20)))
        RAM.zero(guardMaps, pidMax * guardBytes)
        #endif
        precondition(Window.start + 4 * Window.stride <= current && end <= 1 << 30)
        RAM.zero(current + 2048, 4 * 64)
        RAM.set(current, 0)
        activate(0)
    }

    private static func base(_ index: Int) -> UInt64 {
        precondition(index >= 0 && index < pidMax)
        let i = UInt64(index)
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        #if arch(x86_64) || (NATIVE_DISK && !XFCE)
        // The lower table pairs are permanently reserved at boot.
        // Grow downwards through the identity-mapped tail of the frame
        // pool on demand, opposite to the allocator's normal scan order.
        if i >= fixedSlots { return poolEnd - (i - fixedSlots + 1) * 2 * tableBytes }
        #endif
        #elseif !NATIVE_DISK || XFCE
        if i >= firstSlots { return extraTables + (i - firstSlots) * 2 * tableBytes }
        #endif
        return tables + i * 2 * tableBytes
    }

    #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
    private static func tableIndex(_ table: UInt64) -> UInt64 {
        #if arch(x86_64) || (NATIVE_DISK && !XFCE)
        if table < tables {
            precondition(table >= end && table < poolEnd)
            return fixedSlots + (poolEnd - table) / (2 * tableBytes) - 1
        }
        #endif
        return (table - tables) / (2 * tableBytes)
    }
    #endif

    // Never read a dormant upper slot during a VM walk. On amd64 its
    // prospective storage may still belong to an ordinary user mapping.
    private static func hasTables(_ table: UInt64) -> Bool {
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        let index = tableIndex(table)
        return index < fixedSlots || RAM.get(current + 16) & (1 << index) != 0
        #else
        return true
        #endif
    }

    // A single live frame can block one amd64 table pair while later
    // candidates remain usable. Select a slot before scanning the parent's
    // mappings for fork credits. Selection never claims a frame.
    static func firstAvailableTableSlot(_ candidates: UInt64) -> Int? {
        #if (XFCE && PACKAGES && arch(x86_64)) || (NATIVE_DISK && !XFCE)
        var remaining = candidates
        while remaining != 0 {
            let index = remaining.trailingZeroBitCount
            if index < fixedSlots { return index }
            let first = frameIndex(base(index))
            if unsafe frames.runAvailable(first: first, count: Int(2 * tableBytes / page)) { return index }
            remaining &= remaining - 1
        }
        return nil
        #else
        return candidates == 0 ? nil : candidates.trailingZeroBitCount
        #endif
    }

    static func reserveProcess(_ index: Int, preserving: Int = 0) -> Bool {
        requireQuiescent(index)
        guard free >= preserving else { return false }
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        if index >= fixedSlots {
            let table = base(index)
            precondition(!hasTables(table))
            #if arch(x86_64) || (NATIVE_DISK && !XFCE)
            let count = Int(2 * tableBytes / page)
            guard free - preserving >= count,
                  unsafe frames.reserveRun(first: frameIndex(table), count: count)
            else { return false }
            #endif
            RAM.zero(table, 2 * tableBytes)
            RAM.set(current + 16, RAM.get(current + 16) | (1 << index))
        }
        #endif
        return true
    }

    // Build the window before publication. Every cached worker has left
    // its private root and completed a local invalidation before join.
    static func workerRoot(_ index: Int, cpu: Int) -> UInt64 {
        if SMP.count > 1 { SMP.requireWriter() }
        let window = Window.worker(cpu)
        precondition(window.address != installed.address)
        if window.table == 0 { window.prepare() }
        select(index, in: window, live: false)
        #if arch(arm64)
        return window.address | (UInt64(cpu + 1) << 48)
        #else
        return window.address
        #endif
    }

    // A root change is a full local TLB and instruction synchronization
    // point. Finish before releasing the mailbox or handing the directory writer back.
    static func enterWindow(_ address: UInt64, slot index: Int, cpu: UInt64) {
        precondition(installed.address == root)
        if address != 0 {
            precondition(address & addressMask == Window.worker(Int(cpu)).address)
            smp_vm_switch(address)
        } else { precondition(cpu == 0) }
        precondition(leaves == base(index))
    }

    // The dispatcher has already activated the correct root on this CPU.
    // CPU 0 alone uses the boot root for user mode. Other CPUs only use
    // its immutable supervisor mappings on the way to a private window.
    static func returnRoot(_ index: Int, cpu: UInt64) -> UInt64 {
        let address = smp_vm_root()
        let window = Window(address & addressMask)
        precondition(window.table == base(index))
        precondition(window.address == (cpu == 0 ? root : Window.worker(Int(cpu)).address))
        return cpu == 0 ? 0 : address
    }

    static func leaveWindow() {
        if installed.address != root { smp_vm_switch(root) }
    }

    // A CPU acquiring the directory writer after another CPU may retain an inactive
    // translation under the boot root. Invalidate before using the alias.
    static func refreshWindow() {
        flush_tlb()
        sync_code()
    }

    // A worker may copy a small result only into a resident, uniquely owned
    // writable page. The reservation pins these tables and prevents
    // fork, remapping or frame reuse until after the copy.
    private static func workerWritableFrame(_ table: UInt64, _ address: UInt64,
                                            stack: Bool) -> UInt64? {
        let leaf = table + address / page * 8
        let bits = RAM.get(leaf)
        #if arch(x86_64)
        guard bits & 1 != 0 else { return nil }
        #else
        guard bits & 3 == 3 else { return nil }
        #endif
        guard permits(bits, writing: true),
              bits & (UserPage.inaccessible | sharedReadOnly | copyOnWrite) == 0
        else { return nil }
        let physical = bits & addressMask
        guard inPool(physical), physical & mask == 0 else { return nil }
        let backing = RAM.get(leaf + tableBytes)
        #if arch(x86_64)
        guard backing & 3 == 3 else { return nil }
        #else
        guard backing & 3 == 3, backing & readOnly == 0 else { return nil }
        #endif
        // Only private anonymous storage or a page in the main stack is
        // eligible. The main stack has no anonymous tag, but mmap/MAP_FIXED,
        // mprotect and munmap cannot replace it. A file or shared object can
        // have one current mapping and still be observed through a new one.
        let policy = anonymous | heap | external | UserPage.executable | UserPage.zeroOnFork
        let expected = stack ? UInt64(0) : anonymous
        // A writable, non-COW anonymous or stack leaf with a writable
        // supervisor alias has exactly one owner. Fork protects both
        // aliases before sharing, and waits for this VM's users. Avoid
        // borrowing the global allocator while other CPUs can mutate it.
        guard backing & addressMask == physical, backing & policy == expected else { return nil }
        return physical
    }

    private static func workerTimespecFrames(_ index: Int, stackBytes: UInt64,
                                             at address: UInt64) -> (UInt64, UInt64?)? {
        // Restrict workers to the permanently allocated lower leaf tables.
        // Sparse, high, guard and unmapped ranges use the ordinary fault path.
        guard index >= 0 && index < pidMax, address >= AnonymousMemory.lowerBound,
              address < stackTop && 16 <= stackTop - address else { return nil }
        guard stackBytes >= UInt64(InitialStack.maximumBytes),
              stackBytes <= ProcessResources.maximumStack,
              stackBytes <= stackTop - trampoline else { return nil }
        let stack = address >= stackTop - stackBytes
        let table = base(index)
        let first = Int(min(16, page - (address & mask)))
        guard let physical = workerWritableFrame(table, address, stack: stack) else { return nil }
        let second: UInt64?
        if first < 16 {
            // Validate the second page before writing any byte to the first.
            guard let next = workerWritableFrame(table, address + UInt64(first), stack: stack)
            else { return nil }
            second = next
        } else { second = nil }
        return (physical, second)
    }

    // A CPU can retain a private-output hint after a successful
    // clock_getres. Recheck on every worker call because fork, COW, mmap and
    // faults can change the page between dispatches.
    static func workerCanWriteTimespec(_ index: Int, stackBytes: UInt64,
                                       at address: UInt64) -> Bool {
        workerTimespecFrames(index, stackBytes: stackBytes, at: address) != nil
    }

    static func workerWriteTimespec(_ index: Int, stackBytes: UInt64, at address: UInt64,
                                    seconds: UInt64, nanos: UInt64) -> Bool {
        guard let (physical, second) = workerTimespecFrames(index, stackBytes: stackBytes,
                                                             at: address) else { return false }
        let first = Int(min(16, page - (address & mask)))
        func copy(_ pa: UInt64, offset: Int, count: Int, start: Int) {
            RAM.edit(pa + UInt64(offset), count) { output in
                for i in 0..<count {
                    let position = start + i
                    let value = position < 8 ? seconds : nanos
                    output[i] = UInt8(truncatingIfNeeded: value >> (8 * (position & 7)))
                }
            }
        }
        copy(physical, offset: Int(address & mask), count: first, start: 0)
        if let second { copy(second, offset: 0, count: 16 - first, start: first) }
        return true
    }

    // Read a small resident private buffer using the selected process's
    // leaves under the VM reservation. Pending-zero, shared, file-backed
    // and unmapped pages require ordinary dispatch.
    private static func workerReadableFrame(_ table: UInt64, _ address: UInt64,
                                            stack: Bool) -> UInt64? {
        let leaf = table + address / page * 8
        let bits = RAM.get(leaf)
        #if arch(x86_64)
        guard bits & 1 != 0 else { return nil }
        #else
        guard bits & 3 == 3 else { return nil }
        #endif
        guard !pendingZero(bits), permits(bits, writing: false) else { return nil }
        let physical = bits & addressMask
        guard inPool(physical), physical & mask == 0 else { return nil }
        let backing = RAM.get(leaf + tableBytes)
        let policy = anonymous | heap | external | UserPage.executable | UserPage.zeroOnFork
        let expected = stack ? UInt64(0) : anonymous
        guard backing & addressMask == physical,
              backing & policy == expected else { return nil }
        return physical
    }

    // Valid only for the duration of the caller's VM reservation.
    private static func workerPrivateRange(_ index: Int, stackBytes: UInt64,
                                           at address: UInt64, count: Int) -> (UInt64, Bool)? {
        guard index >= 0 && index < pidMax, count >= 0 && count <= Int(page),
              address >= AnonymousMemory.lowerBound, address < stackTop,
              UInt64(count) <= stackTop - address,
              stackBytes >= UInt64(InitialStack.maximumBytes),
              stackBytes <= ProcessResources.maximumStack,
              stackBytes <= stackTop - trampoline else { return nil }
        let table = base(index)
        guard hasTables(table) else { return nil }
        return (table, address >= stackTop - stackBytes)
    }

    // One page of private input, even when it straddles two physical pages.
    // No pointer or frame escapes the VM reservation. Larger and shared
    // buffers require ordinary dispatch until there is an independently pinned VM view.
    static func workerReadPrivatePage(_ index: Int, stackBytes: UInt64,
                                      at address: UInt64,
                                      into output: inout MutableSpan<UInt8>) -> Bool {
        let count = output.count
        guard let (table, stack) = workerPrivateRange(index, stackBytes: stackBytes,
                                                       at: address, count: count) else { return false }
        // A zero-byte read succeeds for a bounded user address without
        // touching its leaf or the destination, even if that page is absent.
        // The caller must keep the VM reservation held through both passes below:
        // otherwise a second-page fault could leave a partial result.
        var offset = 0
        // Validate the entire range before exposing even the first byte.
        while offset < count {
            let va = address + UInt64(offset)
            guard workerReadableFrame(table, va, stack: stack) != nil else { return false }
            offset += min(count - offset, Int(page - (va & mask)))
        }
        offset = 0
        while offset < count {
            let va = address + UInt64(offset)
            let length = min(count - offset, Int(page - (va & mask)))
            guard let physical = workerReadableFrame(table, va, stack: stack) else { return false }
            RAM.read(physical + (va & mask), length) { bytes in
                for i in 0..<length { output[offset + i] = bytes[i] }
            }
            offset += length
        }
        return true
    }

    static func workerReadPrivate(_ index: Int, stackBytes: UInt64, at address: UInt64,
                                  count: Int, into output: inout InlineArray<256, UInt8>) -> Bool {
        guard index >= 0 && index < pidMax, count >= 0 && count <= output.count,
              address >= AnonymousMemory.lowerBound, address < stackTop,
              UInt64(count) <= stackTop - address,
              stackBytes >= UInt64(InitialStack.maximumBytes),
              stackBytes <= ProcessResources.maximumStack,
              stackBytes <= stackTop - trampoline else { return false }
        let table = base(index)
        guard hasTables(table) else { return false }
        // A zero-byte read succeeds for a bounded user address without
        // touching its leaf or the destination, even if that page is absent.
        // The caller must keep the VM reservation held through both passes below:
        // otherwise a second-page fault could leave a partial result.
        let stack = address >= stackTop - stackBytes
        var offset = 0
        // Validate the entire range before exposing even the first byte.
        while offset < count {
            let va = address + UInt64(offset)
            guard workerReadableFrame(table, va, stack: stack) != nil else { return false }
            offset += min(count - offset, Int(page - (va & mask)))
        }
        offset = 0
        while offset < count {
            let va = address + UInt64(offset)
            let length = min(count - offset, Int(page - (va & mask)))
            guard let physical = workerReadableFrame(table, va, stack: stack) else { return false }
            RAM.read(physical + (va & mask), length) { bytes in
                for i in 0..<length { output[offset + i] = bytes[i] }
            }
            offset += length
        }
        return true
    }

    // Publish a small result into one process's resident, exclusive pages.
    // The caller holds its reservation through the preflight and copy, so a rejected
    // second page never leaves a partially written first page. COW, shared,
    // file-backed and pending-zero pages use the ordinary copyout path.
    static func workerWritePrivatePage(_ index: Int, stackBytes: UInt64, at address: UInt64,
                                       from input: Span<UInt8>) -> Bool {
        let count = input.count
        guard let (table, stack) = workerPrivateRange(index, stackBytes: stackBytes,
                                                       at: address, count: count) else { return false }
        // Zero bytes succeed at a bounded address without touching a leaf.
        var offset = 0
        while offset < count {
            let va = address + UInt64(offset)
            guard workerWritableFrame(table, va, stack: stack) != nil else { return false }
            offset += min(count - offset, Int(page - (va & mask)))
        }
        offset = 0
        while offset < count {
            let va = address + UInt64(offset)
            let length = min(count - offset, Int(page - (va & mask)))
            guard let physical = workerWritableFrame(table, va, stack: stack) else { return false }
            RAM.edit(physical + (va & mask), length) { bytes in
                for i in 0..<length { bytes[i] = input[offset + i] }
            }
            offset += length
        }
        return true
    }

    static func workerWritePrivate(_ index: Int, stackBytes: UInt64, at address: UInt64,
                                   from input: Span<UInt8>) -> Bool {
        let count = input.count
        guard index >= 0 && index < pidMax, count <= 256,
              address >= AnonymousMemory.lowerBound, address < stackTop,
              UInt64(count) <= stackTop - address,
              stackBytes >= UInt64(InitialStack.maximumBytes),
              stackBytes <= ProcessResources.maximumStack,
              stackBytes <= stackTop - trampoline else { return false }
        let table = base(index)
        guard hasTables(table) else { return false }
        // Zero bytes succeed at a bounded address without touching a leaf.
        let stack = address >= stackTop - stackBytes
        var offset = 0
        while offset < count {
            let va = address + UInt64(offset)
            guard workerWritableFrame(table, va, stack: stack) != nil else { return false }
            offset += min(count - offset, Int(page - (va & mask)))
        }
        offset = 0
        while offset < count {
            let va = address + UInt64(offset)
            let length = min(count - offset, Int(page - (va & mask)))
            guard let physical = workerWritableFrame(table, va, stack: stack) else { return false }
            RAM.edit(physical + (va & mask), length) { bytes in
                for i in 0..<length { bytes[i] = input[offset + i] }
            }
            offset += length
        }
        return true
    }

    #if VM_CHECKS && XFCE && PACKAGES
    // The VM fixture runs before an executable has installed its main stack.
    // Map one real stack leaf so it can check the worker's no-tag stack path.
    static func vmMapWorkerStackPage() -> UInt64 {
        let address = stackTop - page
        precondition(RAM.get(slot(address)) == 0 && free > 0)
        map(address, stackTop, 3)
        flush_tlb()
        return address
    }
    #endif

    static func activate(_ index: Int) {
        if SMP.count > 1 {
            SMP.requireWriter()
            let cpu = smp_cpu_id()
            if cpu != 0 && installed.address == root {
                let address = workerRoot(index, cpu: Int(cpu))
                enterWindow(address, slot: index, cpu: cpu)
                return
            }
        }
        select(index, in: installed, live: true)
    }

    // Cached windows share leaf tables. Structural changes must update
    // every referring directory, including dormant ones, before reuse.
    private static func eachWindow(for table: UInt64, _ body: (Window) -> Void) {
        let boot = Window(root)
        if boot.table == table { body(boot) }
        for cpu in 0..<4 {
            let window = Window.worker(cpu)
            if window.table == table { body(window) }
        }
    }

    private static func select(_ index: Int, in window: Window, live: Bool) {
        let next = base(index)
        precondition(hasTables(next))
        let old = window.table
        if old == next { return }
        let userDirectory = window.user
        let kernelDirectory = window.supervisor
        #if arch(x86_64)
        let flags: UInt64 = 7
        #else
        let flags: UInt64 = 3
        #endif
        #if XFCE && PACKAGES
        switchSparse(old, active: false, in: window.sparse)
        #endif
        // Break before make. Invalidate both views before changing the PAs.
        #if XFCE || NATIVE_DISK
        // Preserve the privileged kernel or MMIO mappings.
        // There are no user PTEs or supervisor aliases for this gap.
        RAM.zero(userDirectory, stackTop / block * 8)
        RAM.zero(userDirectory + AnonymousMemory.highStart / block * 8,
                 (end - AnonymousMemory.highStart) / block * 8)
        #else
        RAM.zero(userDirectory, end / block * 8)
        #endif
        RAM.zero(kernelDirectory, end / block * 8)
        if live { flush_tlb() }
        for i in 0..<(end / block) {
            #if XFCE || NATIVE_DISK
            if i >= stackTop / block && i < AnonymousMemory.highStart / block { continue }
            #endif
            let table = next + i * page
            RAM.set(userDirectory + i * 8, table | flags)
            RAM.set(kernelDirectory + i * 8, (table + tableBytes) | 3)
        }
        #if XFCE && PACKAGES
        switchSparse(next, active: true, in: window.sparse)
        #endif
        RAM.set(window.metadata, next)
        RAM.set(window.metadata + 24, UInt64(index))
        #if arch(arm64)
        RAM.set(window.metadata + 8, guardBase(index))
        #endif
        if live { refreshWindow() }
    }

    #if XFCE && PACKAGES
    // Package guests relocate the low leaf banks, leaving supervisor RAM
    // after DMA and bootstrap tables free. Reuse [root+34, root+46) MiB
    // for 1,536 user/alias pairs with the usual tableBytes displacement.
    // Metadata (free stack, per-process chains, arm64 guard maps) fits in
    // the next MiB. Only occupied 2 MiB slices participate in VM walks.
    private static let pairStart = root + (34 << 20)
    private static let pairPool = root + (46 << 20)
    private static let pairCount = (pairPool - pairStart) / (2 * page)

    private static func pairHead(_ table: UInt64) -> UInt64 {
        current + 1024 + tableIndex(table) * 8
    }

    // Each node holds next, address of the incoming link, VA, and a
    // 512-bit guard bitmap. Index by PA so a leaf knows its active VA.
    private static func node(_ leaf: UInt64) -> UInt64 {
        precondition(leaf >= pairStart && leaf < pairPool)
        return pairPool + 16384 + (leaf - pairStart) / page * 128
    }

    private static func setupPairs() {
        precondition(tableBytes == block && pairCount < 2048)
        precondition(node(pairPool - page) + 128 <= root + (47 << 20))
        precondition(boundWord(base(Int(pidMax) - 1)) + 8 <= pairHead(base(0)))
        precondition(pairHead(base(Int(pidMax) - 1)) + 8 <= current + 2048)
        RAM.set(pairPool, pairCount)
        for i in 0..<pairCount {
            let offset = i * page
            RAM.set(pairPool + (i + 1) * 8, pairStart + offset + (offset / tableBytes) * tableBytes)
        }
    }

    private static func eachPair(_ table: UInt64, _ body: (UInt64, UInt64) -> Void) {
        var pair = RAM.get(pairHead(table))
        while pair != 0 {
            let info = node(pair)
            let next = RAM.get(info)
            body(pair, RAM.get(info + 16))
            pair = next
        }
    }

    private static func takePair(_ table: UInt64, _ address: UInt64) -> UInt64 {
        let count = RAM.get(pairPool)
        precondition(count > 0)
        RAM.set(pairPool, count - 1)
        let pair = RAM.get(pairPool + count * 8)
        let head = pairHead(table), next = RAM.get(head), info = node(pair)
        RAM.zero(pair, page)
        RAM.zero(pair + tableBytes, page)
        RAM.set(info, next)
        RAM.set(info + 8, head)
        RAM.set(info + 16, address)
        #if arch(arm64)
        RAM.zero(info + 24, 64)
        #endif
        if next != 0 { RAM.set(node(next) + 8, info) }
        RAM.set(head, pair)
        return pair
    }

    // Unlink in constant time, even when munmap punches a hole in a chain.
    // The caller detaches active directories and flushes before reuse.
    private static func returnPair(_ pair: UInt64) {
        let info = node(pair)
        let next = RAM.get(info), link = RAM.get(info + 8)
        precondition(RAM.get(link) == pair)
        RAM.set(link, next)
        if next != 0 { RAM.set(node(next) + 8, link) }
        let count = RAM.get(pairPool)
        precondition(count < pairCount)
        RAM.set(pairPool + (count + 1) * 8, pair)
        RAM.set(pairPool, count + 1)
    }

    // Missing directories contain no mappings. Skip whole untouched slices
    // during next-fit search, without installing page tables speculatively.
    static func firstExtendedMapping(_ address: UInt64, _ limit: UInt64) -> UInt64 {
        var va = address
        while va < limit {
            let next = min(limit, (va & ~(block - 1)) + block)
            let pair = RAM.get(sparseEntry(va)) & addressMask
            if pair == 0 { va = next; continue }
            while va < next {
                if RAM.get(pair + (va / page & 511) * 8) != 0 { return va }
                va += page
            }
        }
        return limit
    }

    private static func trimPairs(_ start: UInt64, _ limit: UInt64) {
        var va = start & ~(block - 1)
        while va < limit {
            let pair = RAM.get(sparseEntry(va)) & addressMask
            if pair != 0 && firstExtendedMapping(va, va + block) == va + block {
                setSparse(va, 0)
                returnPair(pair)
            }
            va += block
        }
    }

    // Preflight the entire table budget, then use the ordinary frame,
    // alias and protection paths. Any failed commit unwinds empty pairs.
    static func installExtended(_ address: UInt64, _ count: UInt64, _ prot: UInt64,
                                guardOnly: Bool = false) -> Bool {
        changingTranslations()
        guard address >= AnonymousMemory.extendedStart && address < AnonymousMemory.extendedEnd,
              address & mask == 0, count > 0, count <= AnonymousMemory.extendedEnd - address,
              !guardOnly || prot == 0 else { return false }
        let first = address & ~(block - 1), limit = (address + count + mask) & ~mask
        var needed: UInt64 = 0
        var va = first
        while va < limit {
            if RAM.get(sparseEntry(va)) == 0 { needed += 1 }
            va += block
        }
        guard needed <= RAM.get(pairPool) else { return false }
        if needed != 0 {
            va = first
            while va < limit {
                if RAM.get(sparseEntry(va)) == 0 { setSparse(va, takePair(leaves, va)) }
                va += block
            }
        }
        let ok = guardOnly ? reserveGuard(address, count) : populate(address, count, prot)
        if needed != 0 && !ok { trimPairs(first, limit); flush_tlb() }
        return ok
    }

    // The kernel/MMIO hole in the low user arena never has user or alias
    // directory entries. Its 128 unused pairs of leaf tables can instead
    // serve any 128 distinct 2 MiB slices of the high sparse arena. The
    // physical frames and COW accounting stay in the normal VM paths.
    private static let sparseDirectory = root + 0x10000
    private static let sparseSlots = (AnonymousMemory.highStart - stackTop) / block
    private static let sparseDirectories = (AnonymousMemory.extendedEnd - AnonymousMemory.sparseStart) >> 30
    private static let sparseLists = sparseDirectory + 2 * sparseDirectories * page

    private static func sparseList(_ table: UInt64) -> UInt64 {
        sparseLists + tableIndex(table) * sparseSlots * 8
    }

    private static func setupSparse() {
        precondition(sparseLists + pidMax * sparseSlots * 8 <= Window.start)
        #if arch(arm64)
        precondition(guardMaps + pidMax * guardBytes <= Window.sparseStart)
        #endif
        precondition(Window.sparseStart + 4 * 2 * sparseDirectories * page <= root + (6 << 20))
        precondition(AnonymousMemory.extendedEnd <= alias && alias + AnonymousMemory.extendedEnd <= 1 << 39)
        RAM.zero(sparseDirectory, sparseLists - sparseDirectory + pidMax * sparseSlots * 8)
        #if arch(x86_64)
        installSparseDirectories(top: low, at: sparseDirectory)
        #else
        installSparseDirectories(top: root, at: sparseDirectory)
        #endif
    }

    private static func installSparseDirectories(top: UInt64, at start: UInt64) {
        for i in 0..<(2 * sparseDirectories) {
            let entry = start + i * page
            let user = i < sparseDirectories
            let address = AnonymousMemory.sparseStart + (user ? 0 : alias) + ((i % sparseDirectories) << 30)
            let offset = (address >> 30) * 8
            #if arch(x86_64)
            RAM.set(top + offset, entry | (user ? 7 : 3 | nx))
            #else
            RAM.set(top + offset, entry | 3)
            #endif
        }
    }

    private static func sparseEntry(_ va: UInt64, in bank: UInt64 = installed.sparse) -> UInt64 {
        precondition(va >= AnonymousMemory.sparseStart && va < AnonymousMemory.extendedEnd)
        return bank + ((va - AnonymousMemory.sparseStart) / block) * 8
    }

    private static func setSparse(_ address: UInt64, _ table: UInt64) {
        eachWindow(for: leaves) { setSparse(address, table, in: $0.sparse) }
    }

    private static func setSparse(_ address: UInt64, _ table: UInt64, in bank: UInt64) {
        let entry = sparseEntry(address, in: bank)
        #if arch(x86_64)
        let access: UInt64 = 7
        #else
        let access: UInt64 = 3
        #endif
        RAM.set(entry, table == 0 ? 0 : table | access)
        RAM.set(entry + sparseDirectories * page, table == 0 ? 0 : (table + tableBytes) | 3)
    }

    private static func switchSparse(_ table: UInt64, active: Bool, in bank: UInt64) {
        if table == 0 { return }
        eachPair(table) { pair, va in setSparse(va, active ? pair : 0, in: bank) }
        if pageCount(table) <= stackTop / page { return }
        let list = sparseList(table)
        for i in 0..<sparseSlots {
            let va = RAM.get(list + i * 8)
            if va != 0 { setSparse(va, active ? table + (stackTop / block + i) * page : 0, in: bank) }
        }
    }

    static func prepareSparse(_ range: Range<UInt64>, pageInSwap: Bool = true) -> Bool {
        changingTranslations()
        let list = sparseList(leaves)
        let first = range.lowerBound & ~(block - 1)
        var needed: UInt64 = 0
        var va = first
        while va < range.upperBound {
            if RAM.get(sparseEntry(va)) == 0 { needed += 1 }
            va += block
        }
        if needed == 0 { return true }
        var available: UInt64 = 0
        for i in 0..<sparseSlots where RAM.get(list + i * 8) == 0 { available += 1 }
        guard needed <= available else { return false }
        // A failed commit must not strand empty tables. Only inspect
        // existing leaves under pressure. MAP_FIXED and RX need a frame
        // for a swapped page, whereas ordinary mprotect can keep it.
        if (range.upperBound - range.lowerBound) / page > UInt64(free) {
            var required = 0
            va = range.lowerBound
            while va < range.upperBound {
                if RAM.get(sparseEntry(va)) == 0 || RAM.get(slot(va)) == uncommitted ||
                   (pageInSwap && onSwap(RAM.get(slot(va) + tableBytes) & addressMask)) {
                    required += 1
                    if required > free { return false }
                }
                va += page
            }
        }
        var i: UInt64 = 0
        va = first
        while va < range.upperBound {
            if RAM.get(sparseEntry(va)) == 0 {
                while RAM.get(list + i * 8) != 0 { i += 1 }
                let offset = stackTop / block + i
                let table = leaves + offset * page
                for j in 0..<UInt64(512) { RAM.set(table + j * 8, uncommitted) }
                RAM.set(list + i * 8, va)
                let bound = boundWord(leaves)
                RAM.set(bound, max(RAM.get(bound), (offset + 1) * 512))
                setSparse(va, table)
            }
            va += block
        }
        flush_tlb()
        return true
    }

    // mprotect(PROT_NONE) preserves committed data and requires no new
    // leaf tables, even when the reservation spans gigabytes. Only private
    // anonymous pages can be committed in this arena.
    static func hideSparse(_ range: Range<UInt64>) {
        changingTranslations()
        let list = sparseList(leaves)
        for i in 0..<sparseSlots {
            let start = RAM.get(list + i * 8)
            if start == 0 || start >= range.upperBound || start + block <= range.lowerBound { continue }
            var va = max(start, range.lowerBound)
            let limit = min(start + block, range.upperBound)
            while va < limit {
                let leaf = slot(va)
                let bits = RAM.get(leaf)
                if bits & 1 != 0 { RAM.set(leaf, UserPage.inaccessible | (bits & wired)) }
                va += page
            }
        }
        flush_tlb()
    }

    // Remove only materialized pages. A partial unmap leaves the rest of
    // its slice and any adjacent reservations intact. Empty tables return
    // to this process's pool, with both views detached before reuse.
    static func resetSparse(_ range: Range<UInt64>) -> UInt64 {
        changingTranslations()
        var removed: UInt64 = 0
        let list = sparseList(leaves)
        for i in 0..<sparseSlots {
            let start = RAM.get(list + i * 8)
            if start == 0 || start >= range.upperBound || start + block <= range.lowerBound { continue }
            let table = leaves + (stackTop / block + i) * page
            var empty = true
            for j in 0..<UInt64(512) {
                let leaf = table + j * 8
                if RAM.get(leaf) == uncommitted { continue }
                if !range.contains(start + j * page) { empty = false; continue }
                #if arch(arm64)
                clearGuard(leaf)
                #endif
                release(leaf)
                RAM.set(leaf, uncommitted)
                removed += page
            }
            if empty {
                setSparse(start, 0)
                RAM.set(list + i * 8, 0)
                RAM.zero(table, page)
            }
        }
        flush_tlb()
        return removed
    }
    #endif

    private static func slot(_ va: UInt64) -> UInt64 {
        #if XFCE && PACKAGES
        if va >= AnonymousMemory.sparseStart {
            let table = RAM.get(sparseEntry(va)) & addressMask
            precondition(table != 0)
            return table + (va / page & 511) * 8
        }
        #endif
        return leaves + va / page * 8
    }

    // A TLS base or altstack may be registered before pages are mapped.
    // Do not let a range cross into the supervisor gap or alias.
    static func addressRange(_ address: UInt64, _ length: UInt64) -> Bool {
        #if XFCE && PACKAGES
        if address >= AnonymousMemory.sparseStart {
            let ceiling = address < AnonymousMemory.sparseEnd ? AnonymousMemory.sparseEnd : AnonymousMemory.extendedEnd
            return address < ceiling && length <= ceiling - address
        }
        #endif
        return address < end && length <= end - address
    }

    // Keep low kernel addresses inaccessible even when their unused leaf
    // storage is serving a high mapping. Validate every directory before
    // consulting slot() on any range supplied from userspace.
    private static func inTables(_ address: UInt64, _ length: UInt64) -> Bool {
        #if XFCE && PACKAGES
        if address >= AnonymousMemory.sparseStart {
            guard addressRange(address, length) else { return false }
            var va = address & ~(block - 1)
            while va < address + length {
                if RAM.get(sparseEntry(va)) == 0 { return false }
                va += block
            }
            return true
        }
        #endif
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        if address < AnonymousMemory.highStart && (address >= stackTop || length > stackTop - address) { return false }
        #endif
        return address < end && length <= end - address
    }

    // Distinguish an unmapped address from an existing mapping that
    // denies this access (including PROT_NONE) in siginfo_t.
    static func faultCode(_ address: UInt64) -> UInt32 {
        inTables(address, 1) && RAM.get(slot(address & ~mask)) != 0 ? 2 : 1
    }

    // AnonymousMemory only queries page-aligned addresses within the arena.
    static func occupied(_ va: UInt64) -> Bool {
        precondition(va >= AnonymousMemory.lowerBound && va < AnonymousMemory.upperBound)
        #if XFCE || NATIVE_DISK
        if va >= trampoline && va < AnonymousMemory.highStart { return true }
        #endif
        return RAM.get(slot(va)) != 0
    }

    // Bootstrap stacks suffice for discovery. After VM self-tests and
    // before scheduling any user thread, wire one boot-sized stack per AP.
    // The low frame bank is contiguous through RAM.direct in all profiles.
    static let kernelStackBytes: UInt64 = 8 << 20
    static func installKernelStack(_ cpu: UInt64) {
        precondition(cpu > 0 && cpu < SMP.count)
        let pages = Int(kernelStackBytes / page)
        let first = upperCount + Int(cpu - 1) * pages
        let bottom = UInt64(RAM.direct(frameAddress(first)))
        let end = UInt64(RAM.direct(frameAddress(first + pages - 1))) + page
        precondition(end == bottom + kernelStackBytes && bottom & mask == 0)
        let reserved = unsafe frames.reserveRun(first: first, count: pages)
        precondition(reserved)
        smp_install_stack(cpu, bottom, end)
    }

    private static func acquire(pinned: Bool = false) -> UInt64 {
        // Callers check the entire operation's budget before touching PTEs.
        guard let index = unsafe frames.take(pinned: pinned) else { preconditionFailure() }
        return frameAddress(index)
    }

    // Bit 58 is software-owned in these arm64 and amd64 leaf formats.
    // Keep the tag only in the supervisor alias, across fork and COW.
    private static let anonymous: UInt64 = 1 << 58
    // amd64 supervisor-alias software bit. Only writable main data and
    // break allocations may be released by a later heap contraction.
    #if arch(x86_64)
    private static let heap: UInt64 = 1 << 57
    #else
    private static let heap: UInt64 = 0
    #endif

    // Private anonymous mappings reserve a frame up front, but no page
    // is resident until the first load, store, kernel copy or mlock. A
    // supervisor-only, read-only zero page traps either EL0/ring 3 access.
    // copyOnWrite retains logical write permission. PROT_NONE and guards
    // are invalid descriptors and cannot be mistaken for these leaves.
    private static func pendingZero(_ bits: UInt64) -> Bool {
        #if XFCE && PACKAGES
        bits & (addressMask | user | 1) == zeroPage | 1
        #else
        false
        #endif
    }

    private static func zeroEntry(_ prot: UInt64, _ backing: UInt64) -> UInt64 {
        precondition(prot == 1 || prot == 3)
        let bits = entry(zeroPage, 1) | (prot == 3 ? copyOnWrite : 0)
        #if XFCE && PACKAGES
        if backing & (anonymous | heap) == anonymous { return bits & ~user }
        #endif
        return bits
    }

    private static func bind(_ slot: UInt64, _ pa: UInt64, _ prot: UInt64, inherit: UInt64 = 0) {
        #if arch(x86_64)
        let bits = nx | 3
        #else
        let bits = normal | pxn | uxn | 3
        #endif
        let policy = (inherit & (UserPage.zeroOnFork | anonymous | heap)) | (prot == 5 ? UserPage.executable : 0)
        let backing = pa | bits | policy
        let permanent = pa == zeroPage || Platform.inImage(pa)
        precondition(!permanent || (pa == zeroPage ? prot != 5 : (prot == 1 || prot == 5)))
        let readOnlyAlias = permanent || (prot == 5 && policy & anonymous != 0)
        RAM.set(slot + tableBytes, readOnlyAlias ? readProtected(backing) : backing)
        if pa == zeroPage && prot != 0 { RAM.set(slot, zeroEntry(prot, backing)) }
        else { RAM.set(slot, mappedEntry(slot, pa, prot)) }
    }

    // This software bit lives in the supervisor alias only. Valid entries
    // are shared RAM, invalid entries are unmapped framebuffer aliases.
    private static let external = UserPage.guardEntry << 1

    // A valid external alias never has the anonymous bit except while a
    // private file view borrows its initial data from a volatile inode.
    // The supervisor alias and user leaf both stay read-only until split.
    private static func privateFile(_ backing: UInt64) -> Bool {
        backing & (external | anonymous | 1) == (external | anonymous | 1)
    }

    // Import the iovec table once. Only descriptors live in private wired
    // pages (1..4). The data is still copied from the caller on demand,
    // after restoring that process's VM. Exclusive dispatch serializes these frame ops.
    struct PipeVectors {
        private var pages = InlineArray<4, UInt64>(repeating: 0)
        private(set) var count = 0
        private(set) var total: UInt64 = 0

        mutating func capture(_ address: UInt64, _ n: UInt64) -> UInt64? {
            precondition(count == 0)
            guard n <= 1024 else { return 22 }
            let needed = (Int(n) + 255) / 256
            if n == 0 { return nil }
            let copied = UserSpace.read(address, n * 16) { bytes in
                guard needed <= free else { return false }
                for i in 0..<needed {
                    let start = i * 4096
                    pages[i] = acquire(pinned: true)
                    RAM.copy(bytes.extracting(start..<min(start + 4096, bytes.count)), to: pages[i])
                }
                return true
            }
            guard let copied else { return 14 }
            guard copied else { return 12 }
            count = Int(n)
            for i in 0..<count {
                let length = element(i).length
                guard length <= UInt64(Int.max) - total else { release(); return 22 }
                total += length
            }
            return nil
        }

        func element(_ index: Int) -> (address: UInt64, length: UInt64) {
            precondition(index >= 0 && index < count)
            return RAM.read(pages[index / 256] + UInt64(index % 256) * 16, 16) {
                ($0.littleWord(at: 0), $0.littleWord(at: 8))
            }
        }

        mutating func release() {
            for i in 0..<((count + 255) / 256) {
                unsafe frames.release(frameIndex(pages[i]), pinned: true)
            }
            count = 0
            total = 0
        }
    }

    // POSIX objects and System V segments own each frame exactly once,
    // even with many mappings in one or more processes.
    struct SharedPages {
        #if (XFCE && PACKAGES) || NATIVE_DISK
        // Each private index page records 512 data frames. Allocate it
        // from the same physical budget without ever mapping it to users.
        private var roots = InlineArray<1920, UInt32>(repeating: 0)
        private func entryAddress(_ n: Int) -> UInt64 {
            // Borrow the table, avoiding a copy of every index per lookup.
            frameAddress(Int(roots.span[n / 512])) + UInt64(n % 512) * 8
        }
        #else
        private var indices = InlineArray<2048, UInt32>(repeating: 0)
        #endif
        private(set) var count = 0

        func frame(_ n: Int) -> Int {
            precondition(n >= 0 && n < count)
            #if (XFCE && PACKAGES) || NATIVE_DISK
            return RAM.read(entryAddress(n), 8) { Int($0.littleWord(at: 0)) }
            #else
            return Int(indices.span[n])
            #endif
        }

        mutating func allocate(_ length: UInt64) -> Bool {
            precondition(count == 0 && length > 0 && length & mask == 0)
            return resize(Int(length / page))
        }

        mutating func resize(_ desired: Int) -> Bool {
            #if (XFCE && PACKAGES) || NATIVE_DISK
            guard desired >= 0, desired <= roots.count * 512 else { return false }
            // Check the whole charge before changing either object or
            // owner metadata. Shrink must succeed even when free is zero.
            let extra = (desired + 511) / 512 - (count + 511) / 512
            guard desired - count + extra <= free else { return false }
            #else
            guard desired >= 0, desired <= indices.count, desired - count <= free else { return false }
            #endif
            while count > desired {
                let index = frame(count - 1)
                unsafe frames.release(index, pinned: true)
                count -= 1
                #if (XFCE && PACKAGES) || NATIVE_DISK
                if count % 512 == 0 { unsafe frames.release(Int(roots[count / 512]), pinned: true) }
                #endif
            }
            while count < desired {
                // Object pages and their private index must stay at the
                // same PA until the object shrinks or is destroyed.
                let pa = acquire(pinned: true)
                RAM.zero(pa, page)
                #if (XFCE && PACKAGES) || NATIVE_DISK
                if count % 512 == 0 { roots[count / 512] = UInt32(frameIndex(acquire(pinned: true))) }
                RAM.edit(entryAddress(count), 8) { $0.storeWord(UInt64(frameIndex(pa)), at: 0) }
                #else
                indices[count] = UInt32(frameIndex(pa))
                #endif
                count += 1
            }
            return true
        }

        mutating func destroy() { _ = resize(0) }

        func clearTail(from offset: Int) {
            let pa = frameAddress(frame(offset / 4096))
            let within = UInt64(offset) & mask
            RAM.zero(pa + within, page - within)
        }

        #if NATIVE_DISK
        // Filesystem metadata uses private pages from the same bounded
        // physical frame budget. No kernel page is mapped into user space.
        mutating func writeChunk(at offset: Int, bytes: Span<UInt8>) -> Bool {
            let within = offset & 4095
            guard offset >= 0, !bytes.isEmpty, bytes.count <= 4096 - within,
                  bytes.count <= count * 4096 - offset else { return false }
            RAM.copy(bytes, to: frameAddress(frame(offset / 4096)) + UInt64(within))
            return true
        }
        #endif

        // A single page borrowed for sendfile. Its only destination is a
        // kernel socket buffer, separate from all potentially aliased pages.
        func withChunk<T>(at offset: Int, count n: Int, _ body: (Span<UInt8>) -> T) -> T? {
            guard offset >= 0, n > 0, n <= count * 4096 - offset else { return nil }
            let within = offset & 4095
            let pa = frameAddress(frame(offset / 4096)) + UInt64(within)
            return RAM.read(pa, min(n, 4096 - within), body)
        }

        // User I/O may point back into this very mapping. Stage one page
        // at a time so no two borrowed spans alias the same physical bytes.
        func transfer(at offset: Int, address: UInt64, count n: Int, writing: Bool) -> Bool {
            guard offset >= 0, n >= 0, n <= count * 4096 - offset,
                  accessible(address, UInt64(n), writing: !writing) else { return false }
            var buffer = InlineArray<4096, UInt8>(repeating: 0)
            var moved = 0
            while moved < n {
                let start = offset + moved
                let within = start & 4095
                let pa = frameAddress(frame(start / 4096)) + UInt64(within)
                let part = min(n - moved, 4096 - within)
                let user = address + UInt64(moved)
                if writing {
                    guard UserSpace.read(user, UInt64(part), { input in
                        for j in 0..<part { buffer[j] = input[j] }
                        return true
                    }) == true else { return false }
                    RAM.copy(buffer.span.extracting(0..<part), to: pa)
                } else {
                    RAM.read(pa, part) { input in
                        for j in 0..<part { buffer[j] = input[j] }
                    }
                    guard UserSpace.write(user, UInt64(part), { output in
                        for j in 0..<part { output[j] = buffer[j] }
                    }) else { return false }
                }
                moved += part
            }
            return true
        }

        func attach(_ address: UInt64, readOnly: Bool) -> Bool {
            map(address, start: 0, count: count, prot: readOnly ? 1 : 3, writable: !readOnly, shared: true)
        }

        func map(_ address: UInt64, start: Int, count n: Int, prot: UInt64,
                 writable: Bool, shared: Bool) -> Bool {
            UserSpace.changingTranslations()
            guard start >= 0, n > 0, n <= count - start, shared || n <= free,
                  prot == 0 || prot == 1 || prot == 3 && (!shared || writable),
                  mappingLimit(address, UInt64(n) * page, replacing: false) != nil else { return false }
            for i in 0..<n {
                let pa = frameAddress(frame(i + start))
                let leaf = slot(address + UInt64(i) * page)
                if shared {
                    bind(leaf, pa, prot)
                    let alias = RAM.get(leaf + tableBytes) | external
                    RAM.set(leaf + tableBytes, writable ? alias : readProtected(alias))
                } else {
                    let copy = acquire()
                    RAM.copy(from: pa, to: copy, count: page)
                    bind(leaf, copy, prot)
                }
            }
            flush_tlb()
            return true
        }
    }

    #if PACKAGES
    // Like the frame allocator, this state is accessed only on the
    // serialized VM path. Keep it independent of Table.access, which can
    // already be borrowed when exec discards the old address space.
    private struct FileViews {
        var pages = PackagePayload.Views<Int>(repeating: 0)
        var borrowed = InlineArray<128, Int>(repeating: 0)
        var writers = PackagePayload.Views<Int>(repeating: 0)
        var modified = PackagePayload.Views<Bool>(repeating: false)
    }
    private nonisolated(unsafe) static var views = FileViews()

    private static func viewIndex(_ index: Int) -> Int {
        #if XFCE
        // View counters track physical payload slots. Skip both the disk
        // records and metadata-only tmpfs slots before the extent bank.
        if index >= DataVolume.fileCount {
            return DataVolume.extentBase / DataVolume.temporaryBytes + (index - DataVolume.fileCount)
        }
        precondition(index < DataVolume.inlineEnd && !DataVolume.slots.contains(index))
        return index < 32 ? index : index - DataVolume.slots.count
        #else
        return index
        #endif
    }
    static func fileBusy(_ index: Int, writersOnly: Bool = false) -> Bool {
        let i = viewIndex(index)
        return writersOnly ? unsafe views.writers[i] != 0 : unsafe views.pages[i] != 0
    }

    static func needsFileSync(_ index: Int) -> Bool {
        let index = viewIndex(index)
        let changed = unsafe views.modified[index] || views.writers[index] > 0
        unsafe views.modified[index] = false
        return changed
    }

    private static func accountFile(_ backing: UInt64, adding: Bool) -> Bool {
        let pa = backing & addressMask
        guard pa >= PackagePayload.base, pa < PackagePayload.end else { return false }
        let offset = Int(pa - PackagePayload.base)
        let file = PackagePayload.index(at: offset)
        let i = viewIndex(file)
        let delta = adding ? 1 : -1
        unsafe views.pages[i] += delta
        if privateFile(backing) {
            unsafe views.borrowed[i] += delta
            // The same deferred frame budget as a demand-zero page. Fork,
            // unmap and exit all pass through this accounting path.
            if adding { unsafe frames.reserveZero() }
            else { unsafe frames.releaseZero() }
        }
        if (DataVolume.slots.contains(file) || file >= DataVolume.fileCount) && readProtected(backing) != backing {
            unsafe views.writers[i] += delta
            unsafe views.modified[i] = true
        }
        return true
    }

    #if XFCE
    // Complete outstanding user accesses before memmove touches any
    // byte of a mapped extent. Exclusive dispatch prevents a new alias during the move.
    static func quiesceFileViews(from first: Int, blocks: Int) {
        guard SMP.count > 1 else { return }
        let start = PackagePayload.base + UInt64(DataVolume.offset(DataVolume.fileCount + first))
        let limit = start + UInt64(blocks * DataVolume.slotBytes)
        for vm in 0..<Int(pidMax) where SMP.activeCPUs(vm) != 0 {
            let table = base(vm)
            for i in 0..<pageCount(table) {
                let old = RAM.get(table + i * 8 + tableBytes)
                let pa = old & addressMask
                if old & external != 0 && pa >= start && pa < limit {
                    SMP.quiesce(vm)
                    break
                }
            }
        }
    }

    // The cache holds contiguous runs. Growing a mapped file can require
    // moving its bytes, even when plenty of free blocks remain elsewhere.
    // Walk every live alias once, including children with inactive tables.
    // Source and destination can overlap, so never rescan a moved leaf.
    static func moveFileViews(from first: Int, to destination: Int, blocks: Int) {
        if SMP.count > 1 { SMP.requireWriter() }
        let start = PackagePayload.base + UInt64(DataVolume.offset(DataVolume.fileCount + first))
        let end = start + UInt64(blocks * DataVolume.slotBytes)
        let target = PackagePayload.base + UInt64(DataVolume.offset(DataVolume.fileCount + destination))
        var remaining = 0
        // Dirty state survives the last munmap until the next sync.
        // Transfer it in memmove order in case the two runs overlap.
        for j in 0..<blocks {
            let offset = destination > first ? blocks - 1 - j : j
            let old = viewIndex(DataVolume.fileCount + first + offset)
            let fresh = viewIndex(DataVolume.fileCount + destination + offset)
            unsafe remaining += views.pages[old]
            let changed = unsafe views.modified[old]
            unsafe views.modified[old] = false
            unsafe views.modified[fresh] = changed
        }
        guard remaining != 0 else { return }
        for process in 0..<pidMax {
            let table = base(Int(process))
            for i in 0..<pageCount(table) {
                let leaf = table + i * 8
                let old = RAM.get(leaf + tableBytes)
                let pa = old & addressMask
                guard old & external != 0, pa >= start, pa < end else { continue }
                let fresh = target + (pa - start)
                precondition(accountFile(old, adding: false))
                rebind(leaf, to: fresh)
                precondition(accountFile(RAM.get(leaf + tableBytes), adding: true))
                remaining -= 1
                if remaining == 0 { return }
            }
        }
        precondition(remaining == 0)
    }
    #endif

    // Inline backing can move only if all live aliases are private.
    static func canDetachPrivateViews(_ index: Int) -> Bool {
        guard index >= 0, index < DataVolume.fileCount, !DataVolume.slots.contains(index) else { return false }
        #if XFCE
        guard index < DataVolume.inlineEnd else { return false }
        #endif
        let i = viewIndex(index)
        return unsafe views.borrowed[i] > 0 && views.pages[i] == views.borrowed[i]
    }

    // A shrinking file may need its slot back before the last private
    // munmap. Preserve the original snapshot behavior for those views.
    // Shared mappings still pin the inode. Only walk live tables when
    // every remaining alias is private and a slot really must be released.
    static func detachPrivateViews(_ index: Int) -> Bool {
        if SMP.count > 1 { SMP.requireWriter() }
        guard canDetachPrivateViews(index) else { return false }
        var remaining = unsafe views.borrowed[viewIndex(index)]
        let start = PackagePayload.base + UInt64(PackagePayload.offset(index))
        let end = start + UInt64(DataVolume.temporaryBytes)
        for process in 0..<pidMax {
            let table = base(Int(process))
            for n in 0..<pageCount(table) {
                let leaf = table + n * 8
                let old = RAM.get(leaf + tableBytes)
                let pa = old & addressMask
                guard privateFile(old), pa >= start, pa < end else { continue }
                SMP.quiesce(Int(process))
                precondition(accountFile(old, adding: false))
                let fresh = acquire()
                RAM.copy(from: pa, to: fresh, count: page)
                RAM.set(leaf + tableBytes, old & ~(external | anonymous))
                rebind(leaf, to: fresh)
                remaining -= 1
                if remaining == 0 { return true }
            }
        }
        preconditionFailure()
    }

    // Complete pages in the inode's own slot can be borrowed without
    // copying. Movable cache extents and partial tails never enter here.
    static func mapPrivateFile(_ index: Int, address: UInt64, offset: UInt64, length: UInt64,
                               size: UInt64, protection: UInt64) -> Bool {
        changingTranslations()
        #if XFCE
        guard index < DataVolume.inlineEnd else { return false }
        #endif
        guard index >= 0, index < DataVolume.fileCount, !DataVolume.slots.contains(index),
              size <= DataVolume.temporaryBytes, offset <= size, length <= size - offset,
              offset & mask == 0, length & mask == 0, length / page <= free,
              protection == 1 || protection == 3,
              let limit = mappingLimit(address, length, replacing: false) else { return false }
        let base = PackagePayload.base + UInt64(PackagePayload.offset(index)) + offset
        var va = address
        while va < limit {
            let leaf = slot(va)
            bind(leaf, base + (va - address), 1)
            let backing = readProtected(RAM.get(leaf + tableBytes)) | external | anonymous
            RAM.set(leaf + tableBytes, backing)
            if protection == 3 { RAM.set(leaf, RAM.get(leaf) | copyOnWrite) }
            precondition(accountFile(backing, adding: true))
            va += page
        }
        flush_tlb()
        return true
    }

    // Only process-shared semaphores have wait keys outside the caller's
    // address space. Stabilize other live views of that page as well.
    static func waitForSharedWord(_ va: UInt64) {
        guard SMP.count > 1, temporaryWord(va) != nil else { return }
        let page = RAM.get(slot(va) + tableBytes) & addressMask
        for vm in 0..<Int(pidMax) where SMP.activeCPUs(vm) != 0 {
            let table = base(vm)
            for i in 0..<pageCount(table) {
                let entry = RAM.get(table + i * 8 + tableBytes)
                if entry & external != 0 && entry & addressMask == page {
                    SMP.waitForReaders(vm)
                    break
                }
            }
        }
    }

    // Resolve a process-shared semaphore by tmpfs inode and byte offset.
    // A private mapping, supervisor alias, disk cache or anonymous frame
    // must never select another process's waiters by virtual address.
    static func temporaryWord(_ va: UInt64) -> (index: Int, offset: UInt64)? {
        guard va & 3 == 0, inTables(va, 4) else { return nil }
        let backing = RAM.get(slot(va) + tableBytes)
        let pa = backing & addressMask
        guard backing & (external | 1) == (external | 1), !privateFile(backing),
              pa >= PackagePayload.base, pa < PackagePayload.end else { return nil }
        let offset = Int(pa - PackagePayload.base)
        let index = PackagePayload.index(at: offset)
        #if XFCE
        if DataVolume.extents.contains(index) {
            let within = offset - DataVolume.offset(index) + Int(va & mask)
            return Filesystem.temporaryWord(block: index - DataVolume.fileCount, within: within)
        }
        #endif
        guard index < DataVolume.fileCount, !DataVolume.slots.contains(index) else { return nil }
        return (index, UInt64(offset - PackagePayload.offset(index)) + (va & mask))
    }

    static func mapFile(_ index: Int, address: UInt64, offset: UInt64, length: UInt64, size: UInt64,
                        protection: UInt64, writable: Bool, volatile: Bool) -> Bool {
        changingTranslations()
        let capacity: Int
        if index >= 0 && index < DataVolume.fileCount {
            #if XFCE
            guard index < DataVolume.inlineEnd && !DataVolume.slots.contains(index) else { return false }
            #endif
            capacity = DataVolume.slots.contains(index) ? DataVolume.slotBytes : DataVolume.temporaryBytes
        } else {
            #if XFCE
            guard DataVolume.extents.contains(index) else { return false }
            capacity = PackagePayload.size - DataVolume.offset(index)
            #else
            return false
            #endif
        }
        guard offset & mask == 0, length > 0,
              size <= capacity, offset <= size, length <= size - offset,
              protection <= 1 || (protection == 3 && writable),
              let limit = mappingLimit(address, length, replacing: false) else { return false }
        var va = address
        // A volatile slot is page-aligned, fully private to this inode,
        // and never flushed. Clear the tail before exposing it, including
        // after slot reuse. setSize clears any holes again on growth.
        // Keep writable partial pages out of persistent snapshots.
        let rounded = limit - address
        let partial = rounded > size - offset
        guard !partial || volatile || protection <= 1 else { return false }
        let base = PackagePayload.base + UInt64(PackagePayload.offset(index)) + offset
        if partial { RAM.zero(base + size - offset, rounded - (size - offset)) }
        while va < limit {
            let pte = slot(va)
            bind(pte, base + (va - address), protection)
            let bits = RAM.get(pte + tableBytes) | external
            let alias = writable && (!partial || volatile) ? bits : readProtected(bits)
            RAM.set(pte + tableBytes, alias)
            precondition(accountFile(alias, adding: true))
            va += page
        }
        flush_tlb()
        return true
    }
    #endif

    // Only valid external RAM entries are shared memory. Framebuffer
    // supervisor aliases are invalid and must never enter this path.
    private static func sharedFrame(_ backing: UInt64) -> Int? {
        guard backing & (external | 1) == (external | 1) else { return nil }
        let pa = backing & addressMask
        guard inPool(pa) else { return nil }
        return frameIndex(pa)
    }

    private static func accountAlias(_ backing: UInt64, adding: Bool) {
        #if PACKAGES
        if accountFile(backing, adding: adding) { return }
        #endif
        guard let index = sharedFrame(backing) else { return }
        PosixSHM.access { $0.alias(index, writable: readProtected(backing) != backing, adding: adding) }
    }

    static func detachShared(_ address: UInt64, length: UInt64) {
        changingTranslations()
        // Only reached for a live, complete attachment. Ordinary munmap
        // cannot punch holes in it or replace it with private mappings.
        for i in 0..<(length / page) {
            #if arch(arm64)
            clearGuard(slot(address + i * page))
            #endif
            let leaf = slot(address + i * page)
            precondition(RAM.get(leaf + tableBytes) & (external | 1) == (external | 1))
            release(leaf)
        }
        flush_tlb()
    }

    #if GRAPHICS && FRAMEBUFFER
    // The supervisor alias of a shared display page stays INVALID. Its
    // software bits hold the mapping type and write ceiling. No copyin,
    // copyout, COW split or frame allocator operation touches these pages.
    private static let video = external
    private static let videoWrite = UserPage.inaccessible

    #if arch(arm64) && XFCE && !GOP
    // Device mappings can survive close, fork and RMFB. Reserve the
    // scanout pages once at boot and never return live aliases to the VM.
    static func clearScanout(_ address: UInt64, _ length: UInt64) { RAM.zero(address, length) }

    static func reserveScanouts() -> UInt64? {
        let pages = Int((KMS.bufferBytes * 2 + KMS.cursorBytes) / page)
        guard let first = unsafe frames.reserveBuffer(count: pages, in: upperCount..<FrameAllocator.capacity)
        else { return nil }
        let address = frameAddress(first)
        RAM.zero(address, UInt64(pages) * page)
        return address
    }
    #endif

    static func installFramebuffer(_ address: UInt64, _ mapping: Framebuffer.Mapping) -> Bool {
        changingTranslations()
        guard let limit = mappingLimit(address, mapping.count, replacing: false) else { return false }
        let tag = video | (mapping.writable ? videoWrite : 0)
        var va = address
        while va < limit {
            let pa = mapping.start + (va - address)
            RAM.set(slot(va) + tableBytes, pa | tag)
            RAM.set(slot(va), mappedEntry(slot(va), pa, mapping.protection))
            va += page
        }
        flush_tlb()
        return true
    }
    #endif

    // Only private RAM is charged to the allocator. Immutable release text
    // and explicitly shared device pages have their own permanent backing.
    private static func charged(_ backing: UInt64) -> Bool {
        let pa = backing & addressMask
        return pa == zeroPage || (inPool(pa) && backing & external == 0)
    }

    // The last 14 MiB before the frame pool are already supervisor-mapped
    // on both CPUs. The UEFI map uses root + [48,49) MiB. This optional
    // md provider never aliases a page table, DMA buffer or regular frame.
    private static let swapStart = root + (50 << 20)
    private static func onSwap(_ pa: UInt64) -> Bool { pa >= swapStart && pa < pool }

    // Memory-backed swap stays directly addressable. Replacing a page
    // changes its PA in both views, never its permissions. The active
    // mapping obeys break-before-make, inactive roots flush on activation.
    private static func relocate(_ leaf: UInt64, to fresh: UInt64) {
        let backing = RAM.get(leaf + tableBytes)
        precondition(backing & (anonymous | external | UserPage.executable) == anonymous)
        RAM.copy(from: backing & addressMask, to: fresh, count: page)
        rebind(leaf, to: fresh)
    }

    private static func rebind(_ leaf: UInt64, to fresh: UInt64) {
        let bits = RAM.get(leaf)
        let backing = RAM.get(leaf + tableBytes)
        // A locked swap or borrowed file page can become a managed
        // frame. Page-out excludes locks, so no pin moves the other way.
        if bits & wired != 0 && inPool(fresh) { unsafe frames.pin(frameIndex(fresh)) }
        var active = leaf >= leaves && leaf - leaves < tableBytes
        var va = active ? (leaf - leaves) / 8 * page : 0
        #if XFCE && PACKAGES
        if leaf >= pairStart && leaf < pairPool {
            va = RAM.get(node(leaf) + 16) + (leaf & mask) / 8 * page
            active = RAM.get(sparseEntry(va)) & addressMask == leaf & ~mask
        } else if va >= stackTop && va < AnonymousMemory.highStart {
            let base = RAM.get(sparseList(leaves) + (va - stackTop) / block * 8)
            va = base + (va & (block - 1))
        }
        #endif
        RAM.set(leaf, 0)
        RAM.set(leaf + tableBytes, 0)
        if active { flush_page(va, alias + va) }
        RAM.set(leaf + tableBytes, backing & ~addressMask | fresh)
        RAM.set(leaf, bits & 1 != 0 ? bits & ~addressMask | fresh : bits)
        if active { flush_page(va, alias + va) }
    }

    private static func pageOut(_ leaf: UInt64) {
        let backing = RAM.get(leaf + tableBytes)
        guard backing & (anonymous | heap | external | UserPage.executable) == anonymous else { return }
        let pa = backing & addressMask
        guard inPool(pa), RAM.get(leaf) & (wired | copyOnWrite | sharedReadOnly) == 0,
              unsafe !frames.shared(frameIndex(pa)) else { return }
        let index = SwapDevice.take(leaf)
        relocate(leaf, to: swapStart + UInt64(index) * page)
        unsafe frames.release(frameIndex(pa))
    }

    private static func pageIn(_ leaf: UInt64, _ pa: UInt64) {
        relocate(leaf, to: acquire())
        SwapDevice.release(Int((pa - swapStart) / page), leaf: leaf, pagedIn: true)
    }

    // An allocation that would fail can reclaim private anonymous pages
    // without reducing the COW credits reserved for future user writes.
    private static func reclaim(_ requested: Int, excluding replaced: Range<UInt64>) -> Bool {
        guard SwapDevice.remaining >= requested - free else { return false }
        // The caller already counted frames in the replaced range as
        // recoverable. Exclude only that process, even for high aliases.
        #if XFCE && PACKAGES
        if replaced.lowerBound >= AnonymousMemory.sparseStart &&
           replaced.lowerBound < AnonymousMemory.sparseEnd { return false }
        #endif
        for index in 0..<Int(pidMax) {
            let table = base(index)
            guard hasTables(table) else { continue }
            SMP.quiesce(index)
            for i in (AnonymousMemory.lowerBound / page)..<pageCount(table) {
                if table == leaves && replaced.contains(i * page) { continue }
                pageOut(table + i * 8)
                if free >= requested { return true }
                if SwapDevice.remaining == 0 { return false }
            }
            #if XFCE && PACKAGES
            var pair = RAM.get(pairHead(table))
            while pair != 0 {
                let address = RAM.get(node(pair) + 16)
                for i in 0..<UInt64(512) {
                    if table == leaves && replaced.contains(address + i * page) { continue }
                    pageOut(pair + i * 8)
                    if free >= requested { return true }
                    if SwapDevice.remaining == 0 { return false }
                }
                pair = RAM.get(node(pair))
            }
            #endif
        }
        return false
    }

    static func swap(enabling: Bool, force: Bool = false) -> ResultCode {
        if enabling {
            guard !SwapDevice.active else { return .error(16) }
            precondition(swapStart + UInt64(SwapDevice.blocks) * page == pool)
        } else {
            guard SwapDevice.active else { return .error(22) }
            // Force waives the low-water reserve, never physical capacity.
            // The full preflight guarantees all or nothing, including
            // pages belonging to sleeping processes and protected pages.
            guard free >= SwapDevice.used + (force ? 0 : 2) else { return .error(12) }
            for i in 2..<SwapDevice.blocks {
                let leaf = SwapDevice.owner(i)
                if leaf != 0 {
                    if SMP.count > 1 {
                        // Swap slots retain a leaf pointer. Find its owner
                        // before copying the last bytes out of the slot.
                        for vm in 0..<Int(pidMax) where SMP.activeCPUs(vm) != 0 {
                            let table = base(vm)
                            if leaf >= table && leaf - table < tableBytes { SMP.quiesce(vm) }
                            #if XFCE && PACKAGES
                            if leaf >= pairStart && leaf < pairPool {
                                eachPair(table) { pair, _ in
                                    if leaf >= pair && leaf - pair < page { SMP.quiesce(vm) }
                                }
                            }
                            #endif
                        }
                    }
                    pageIn(leaf, swapStart + UInt64(i) * page)
                }
            }
        }
        SwapDevice.enable(enabling)
        return .value(0)
    }

    private static func release(_ slot: UInt64) {
        let backing = RAM.get(slot + tableBytes)
        if backing & addressMask == zeroPage {
            unsafe frames.releaseZero()
        } else if charged(backing) {
            unsafe frames.release(frameIndex(backing & addressMask), pinned: RAM.get(slot) & wired != 0)
        } else if onSwap(backing & addressMask) {
            SwapDevice.release(Int(((backing & addressMask) - swapStart) / page), leaf: slot)
        } else {
            accountAlias(backing, adding: false)
        }
        RAM.set(slot, 0)
        RAM.set(slot + tableBytes, 0)
    }

    #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
    // A high mapping can only be installed through mappingLimit or clone.
    // Track its furthest page per process so fork/exec of a small command
    // need only visit the original low pages. Unmap may overestimate.
    private static func boundWord(_ table: UInt64) -> UInt64 {
        current + 64 + tableIndex(table) * 8
    }
    #endif

    private static func pageCount(_ table: UInt64) -> UInt64 {
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        guard hasTables(table) else { return 0 }
        return max(stackTop / page, RAM.get(boundWord(table)))
        #else
        return end / page
        #endif
    }

    // Non-anonymous RX mappings cannot gain write access through
    // mprotect. This includes copied pages of installed shared libraries.
    // Anonymous runtime code can switch back to RW and still needs COW.
    private static func immutableText(_ backing: UInt64) -> Bool {
        backing & (UserPage.executable | anonymous | external | heap | UserPage.zeroOnFork) == UserPage.executable
    }

    private static func sealed(_ pa: UInt64) -> Bool {
        inPool(pa) && (unsafe frames.sealed(frameIndex(pa)))
    }

    private static func committedPages(forFork: Bool = false) -> Int {
        var count = 0
        func include(_ user: UInt64, _ pages: UInt64) -> Int {
            var count = 0
            let table = user + tableBytes
            for i in 0..<pages {
                let old = RAM.get(table + i * 8)
                if charged(old) && (immutableText(old) || sealed(old & addressMask)) {
                    // A ZERO child needs a private credit. Exec can reclaim a
                    // read-only snapshot only on its final physical reference.
                    if forFork {
                        if old & UserPage.zeroOnFork != 0 { count += 1 }
                    } else if unsafe !frames.shared(frameIndex(old & addressMask)) { count += 1 }
                } else if charged(old) || privateFile(old) ||
                          (forFork && (old & UserPage.zeroOnFork != 0 || onSwap(old & addressMask))) {
                    count += 1
                }
            }
            return count
        }
        count = include(leaves, pageCount(leaves))
        #if XFCE && PACKAGES
        eachPair(leaves) { pair, _ in count += include(pair, 512) }
        #endif
        return count
    }

    private static func discard(_ table: UInt64) {
        for i in 0..<pageCount(table) where RAM.get(table + i * 8) != 0 { release(table + i * 8) }
        #if XFCE && PACKAGES
        eachWindow(for: table) { switchSparse(table, active: false, in: $0.sparse) }
        eachPair(table) { pair, _ in
            for i in 0..<UInt64(512) where RAM.get(pair + i * 8) != 0 { release(pair + i * 8) }
            returnPair(pair)
        }
        RAM.zero(sparseList(table), sparseSlots * 8)
        #endif
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        RAM.set(boundWord(table), 0)
        #endif
        if table == leaves { flush_tlb() }
    }

    // Retire only translations of the address space being edited.
    // Every CPU flushes its private window before it acknowledges exit.
    private static func changingTranslations() {
        if SMP.count > 1 { SMP.quiesce(Int(RAM.get(installed.metadata + 24))) }
    }

    private static func requireQuiescent(_ index: Int) {
        if SMP.count > 1 {
            SMP.requireWriter()
            precondition(SMP.activeCPUs(index) == 0)
        }
    }

    static func destroy(_ index: Int) {
        let table = base(index)
        guard hasTables(table) else { return }
        resetProcess(index)
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        if index >= fixedSlots {
            // Unlink all hardware references before returning these frames.
            eachWindow(for: table) { select(0, in: $0, live: $0.address == installed.address) }
            RAM.set(current + 16, RAM.get(current + 16) & ~(1 << index))
            #if arch(x86_64) || (NATIVE_DISK && !XFCE)
            unsafe frames.releaseRun(first: frameIndex(table), count: Int(2 * tableBytes / page))
            #endif
        }
        #endif
    }

    // A failed RFSPAWN exec may be retried while still borrowing the
    // parent's address space. Keep the reserved slot until child exit.
    static func resetProcess(_ index: Int) {
        SMP.quiesce(index)
        requireQuiescent(index)
        precondition(hasTables(base(index)))
        discard(base(index))
        #if arch(arm64)
        RAM.zero(guardBase(index), guardBytes)
        #endif
    }

    // Only the user PTE carries this bit. It records logical write
    // permission while hardware protects a shared frame from both views.
    private static let copyOnWrite = UserPage.guardEntry << 1

    // A standalone software bit in an invalid leaf reserves an anonymous
    // address without a physical page or COW credit. A real COW mapping
    // always includes hardware valid bits. The supervisor alias stays zero.
    private static let uncommitted = copyOnWrite

    private static func readProtected(_ bits: UInt64) -> UInt64 {
        #if arch(x86_64)
        bits & ~2
        #else
        bits | readOnly
        #endif
    }

    // Allocate from the upper bank first so ordinary desktop operations
    // exercise the extended physical addresses, including fork and swap.
    private static func inPool(_ pa: UInt64) -> Bool {
        #if NATIVE_DISK && !XFCE
        if pa >= highRAM { return pa < highRAM + UInt64(highPages) * page }
        if pa >= upperPool { return pa < upperPool + UInt64(contiguousPages) * page }
        #elseif XFCE && PACKAGES
        if pa >= upperPool { return pa < upperPool + UInt64(upperCount) * page }
        #endif
        return pa >= pool && pa < poolEnd
    }

    private static func frameAddress(_ index: Int) -> UInt64 {
        precondition(index >= 0 && index < FrameAllocator.capacity)
        #if NATIVE_DISK && !XFCE
        if index < highPages { return highRAM + UInt64(index) * page }
        if index < upperCount { return upperPool + UInt64(index - highPages) * page }
        #elseif XFCE && PACKAGES
        if index < upperCount { return upperPool + UInt64(index) * page }
        #endif
        return pool + UInt64(index - upperCount) * page
    }

    #if NATIVE_DISK
    private static func reserveNativeBuffer(_ count: Int) -> Int? {
        // A contiguous ELF snapshot cannot span firmware gaps or the PCI hole.
        #if !XFCE
        let split = highPages
        if split >= count, let first = unsafe frames.reserveBuffer(count: count, in: 0..<split) { return first }
        #else
        let split = 0
        #endif
        if let first = unsafe frames.reserveBuffer(count: count, in: split..<upperCount) { return first }
        #if XFCE && PACKAGES && arch(x86_64)
        // RAM.direct switches from the supervisor alias to an identity
        // mapping at the end of the user range. Never straddle that switch.
        let lower = frameIndex(end)
        if let first = unsafe frames.reserveBuffer(count: count, in: upperCount..<lower) { return first }
        #else
        let lower = upperCount
        #endif
        return unsafe frames.reserveBuffer(count: count, in: lower..<FrameAllocator.capacity)
    }

    // A private snapshot for ELF loading and mmap. The loader copies
    // mutable file bytes into separately charged user pages synchronously.
    static func withNativeBuffer<T>(_ size: UInt64, _ body: (inout MutableSpan<UInt8>) -> T) -> T? {
        guard size > 0, size <= UInt64(free) * page else { return nil }
        let pages = (Int((size + mask) / page) + 63) & ~63
        guard let first = reserveNativeBuffer(pages) else { return nil }
        defer { unsafe frames.releaseRun(first: first, count: pages) }
        let address = frameAddress(first)
        RAM.zero(address, size)
        return RAM.edit(address, Int(size), body)
    }
    #endif

    private static func frameIndex(_ pa: UInt64) -> Int {
        precondition(inPool(pa) && pa & mask == 0)
        #if NATIVE_DISK && !XFCE
        if pa >= highRAM { return Int((pa - highRAM) / page) }
        if pa >= upperPool { return highPages + Int((pa - upperPool) / page) }
        #elseif XFCE && PACKAGES
        if pa >= upperPool { return Int((pa - upperPool) / page) }
        #endif
        return upperCount + Int((pa - pool) / page)
    }

    static func clone(into index: Int) -> Bool {
        changingTranslations()
        let source = leaves
        let target = base(index)
        precondition(source != target)
        // Reserve one private page per COW mapping. Fork can fail for
        // lack of memory, but a later write can always split its page.
        #if XFCE && PACKAGES
        var pairs: UInt64 = 0
        eachPair(source) { _, _ in pairs += 1 }
        guard pairs <= RAM.get(pairPool) else { return false }
        #endif
        guard reserveProcess(index, preserving: committedPages(forFork: true)) else { return false }
        #if arch(arm64)
        RAM.copy(from: guardMap, to: guardBase(index), count: guardBytes)
        #endif
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        RAM.set(boundWord(target), pageCount(source))
        #endif
        #if XFCE && PACKAGES
        RAM.copy(from: sparseList(source), to: sparseList(target), count: sparseSlots * 8)
        #endif
        clonePages(source, target, pageCount(source))
        #if XFCE && PACKAGES
        eachPair(source) { pair, va in
            let copy = takePair(target, va)
            #if arch(arm64)
            RAM.copy(from: node(pair) + 24, to: node(copy) + 24, count: 64)
            #endif
            clonePages(pair, copy, 512)
        }
        eachWindow(for: target) { switchSparse(target, active: true, in: $0.sparse) }
        #endif
        flush_tlb()
        return true
    }

    private static func clonePages(_ source: UInt64, _ target: UInt64, _ count: UInt64) {
        for i in 0..<count {
            let from = source + i * 8
            let to = target + i * 8
            // The child inherits the contents but no user page locks.
            let original = RAM.get(from)
            var bits = original & ~wired
            guard bits != 0 else { continue }
            precondition(RAM.get(to) == 0)
            if bits == UserPage.guardEntry || bits == uncommitted {
                RAM.set(to, bits)
                continue
            }
            let old = RAM.get(from + tableBytes)
            // INHERIT_ZERO on an immutable data page still needs private
            // backing in the child. Its charge was included in the preflight.
            if Platform.inImage(old & addressMask) && old & UserPage.zeroOnFork != 0 {
                unsafe frames.reserveZero()
                bind(to, zeroPage, bits == UserPage.inaccessible ? 0 : 1, inherit: old)
                continue
            }
            // A memory disk page has one owner. Fork gives the child a
            // normal frame and never installs a second alias of the slot.
            if onSwap(old & addressMask) {
                let fresh = acquire()
                if old & UserPage.zeroOnFork != 0 { RAM.zero(fresh, page) }
                else { RAM.copy(from: old & addressMask, to: fresh, count: page) }
                RAM.set(to + tableBytes, old & ~addressMask | fresh)
                RAM.set(to, bits & 1 != 0 ? bits & ~addressMask | fresh : bits)
                continue
            }
            if old & addressMask == zeroPage || !charged(old) {
                if old & addressMask == zeroPage { unsafe frames.reserveZero() }
                else { accountAlias(old, adding: true) }
                RAM.set(to + tableBytes, old)
                RAM.set(to, bits)
                continue
            }
            if old & UserPage.zeroOnFork != 0 {
                let pa = acquire()
                RAM.zero(pa, page)
                let prot: UInt64 = bits == UserPage.inaccessible ? 0 :
                    (permits(bits, writing: true) || bits & copyOnWrite != 0 ? 3 : 1)
                bind(to, pa, prot, inherit: old)
                continue
            }
            if original & wired != 0 && permits(bits, writing: true) {
                // The parent's next store must not fault. The private page
                // was already budgeted by the normal COW preflight.
                let fresh = acquire()
                RAM.copy(from: old & addressMask, to: fresh, count: page)
                bind(to, fresh, 3, inherit: old)
                if codeTag(bits) != 0 { RAM.set(to, RAM.get(to) | codeTag(bits)) }
                continue
            }
            if immutableText(old) || sealed(old & addressMask) {
                precondition(!permits(bits, writing: true) && bits & copyOnWrite == 0)
                unsafe frames.retainReadOnly(frameIndex(old & addressMask))
            } else {
                unsafe frames.retain(frameIndex(old & addressMask))
            }
            if permits(bits, writing: true) {
                bits = readProtected(bits) | copyOnWrite
                RAM.set(from, bits)
            }
            let backing = readProtected(old)
            RAM.set(from + tableBytes, backing)
            RAM.set(to + tableBytes, backing)
            RAM.set(to, bits)
        }
    }

    // A valid user PTE has no need for the inaccessible bit. Reuse
    // it to tag private code caches. The backing's zero-on-fork flag
    // is independent. Explicit mprotect and unmap remove this tag.
    private static func codeTag(_ bits: UInt64) -> UInt64 {
        #if XFCE && PACKAGES
        return bits & 1 != 0 ? bits & UserPage.inaccessible : 0
        #else
        return 0
        #endif
    }

    #if XFCE && PACKAGES
    static func markCodeCache(_ base: UInt64, _ count: UInt64) {
        changingTranslations()
        precondition(base & mask == 0 && inTables(base, count))
        var address = base
        while address < base + count {
            let leaf = slot(address)
            let backing = RAM.get(leaf + tableBytes)
            precondition(backing & (anonymous | heap | external | UserPage.zeroOnFork) == anonymous)
            let bits = RAM.get(leaf)
            precondition(permits(bits, writing: bits & copyOnWrite == 0))
            RAM.set(leaf, bits | UserPage.inaccessible)
            address += page
        }
    }

    static func codeFault(_ address: UInt64, writing: Bool) -> Bool {
        changingTranslations()
        guard inTables(address, 1) else { return false }
        let base = address & ~mask
        let leaf = slot(base)
        let bits = RAM.get(leaf)
        guard codeTag(bits) != 0, executable(base) == writing else { return false }
        // Reuse mprotect's cache maintenance, break-before-make and COW
        // accounting. A store also needs a private supervisor alias.
        guard change(base, page, writing ? 3 : 5) else { return false }
        RAM.set(leaf, RAM.get(leaf) | UserPage.inaccessible)
        if writing && RAM.get(leaf) & copyOnWrite != 0 { return splitWrite(address) }
        return true
    }
    #endif

    #if XFCE && PACKAGES
    static func faultZeroRead(_ address: UInt64) -> Bool {
        changingTranslations()
        guard inTables(address, 1) else { return false }
        let leaf = slot(address)
        let bits = RAM.get(leaf)
        guard pendingZero(bits) else { return false }
        if bits & copyOnWrite != 0 { return splitWrite(address) }
        let old = RAM.get(leaf + tableBytes)
        precondition(old & addressMask == zeroPage && old & anonymous != 0)
        unsafe frames.releaseZero()
        let pa = acquire()
        RAM.zero(pa, page)
        RAM.set(leaf, 0)
        RAM.set(leaf + tableBytes, 0)
        flush_page(address, alias + address)
        bind(leaf, pa, 1, inherit: old)
        flush_page(address, alias + address)
        return true
    }
    #endif

    // Retry a store only for a present, logically writable COW page.
    static func splitWrite(_ address: UInt64) -> Bool {
        changingTranslations()
        guard inTables(address, 1) else { return false }
        let leaf = slot(address)
        let bits = RAM.get(leaf)
        guard bits & copyOnWrite != 0, permits(bits, writing: false) else { return false }
        var old = RAM.get(leaf + tableBytes)
        precondition(old & UserPage.executable == 0)
        var pa = old & addressMask
        if privateFile(old) {
            // The VM does not yield between dropping the alias and copying
            // its bytes. The inode cannot be recycled during the split.
            accountAlias(old, adding: false)
            let fresh = acquire()
            RAM.copy(from: pa, to: fresh, count: page)
            pa = fresh
            old = 0
        } else if pa == zeroPage {
            unsafe frames.releaseZero()
            pa = acquire()
            RAM.zero(pa, page)
        } else if unsafe frames.shared(frameIndex(pa)) {
            // The old page stays pinned by at least one other mapping.
            unsafe frames.release(frameIndex(pa))
            let fresh = acquire()
            RAM.copy(from: pa, to: fresh, count: page)
            pa = fresh
        }
        RAM.set(leaf, 0)
        RAM.set(leaf + tableBytes, 0)
        flush_page(address, alias + address)
        bind(leaf, pa, 3, inherit: old)
        if codeTag(bits) != 0 { RAM.set(leaf, RAM.get(leaf) | codeTag(bits)) }
        flush_page(address, alias + address)
        return true
    }

    // Only whole R or RX pages inside the validated file span qualify.
    // Partial pages and BSS stay private and zero padded.
    private struct ImagePages {
        let first: UInt64
        let limit: UInt64
        let physical: UInt64
        var count: Int { Int((limit - first) / page) }

        init?(_ va: UInt64, _ prot: UInt64, _ bytes: Span<UInt8>) {
            #if FULL_BASE
            guard prot == 1 || prot == 5, bytes.count >= page else { return nil }
            first = (va + mask) & ~mask
            limit = (va + UInt64(bytes.count)) & ~mask
            guard first < limit else { return nil }
            // The release volume is identity-mapped read-only for the
            // lifetime of the VM. Never retain a pointer into other RAM.
            let pa = bytes.withUnsafeBufferPointer { UInt64(UInt(bitPattern: $0.baseAddress!)) }
            guard Platform.inImage(pa),
                  pa & mask == va & mask,
                  UInt64(bytes.count) <= Platform.imageEnd - pa else { return nil }
            physical = pa + (first - va)
            #else
            return nil
            #endif
        }
    }

    private static func mapBytes(_ va: UInt64, _ limit: UInt64, _ prot: UInt64,
                                 _ data: Span<UInt8>, direct: ImagePages?, tag: UInt64 = 0) {
        if let direct {
            map(va & ~mask, direct.first, prot)
            map(direct.limit, limit, prot)
            var address = direct.first
            while address < direct.limit {
                let leaf = slot(address)
                let pa = direct.physical + (address - direct.first)
                bind(leaf, pa, prot)
                address += page
            }
            flush_tlb()
            RAM.copy(data.extracting(0..<Int(direct.first - va)), to: alias + va)
            RAM.copy(data.extracting(Int(direct.limit - va)..<data.count), to: alias + direct.limit)
        } else {
            map(va & ~mask, limit, prot, tag: tag)
            flush_tlb()
            RAM.copy(data, to: alias + va)
        }
        #if arch(arm64)
        if prot == 5 { clean_code(alias + (va & ~mask), limit - (va & ~mask)) }
        #endif
    }

    // Count and validate every page before discarding the old process image.
    // The linker occupies a separate range above all main executable segments.
    private static func required(_ image: ELFImage, _ bytes: Span<UInt8>, linker: Bool,
                                 memory: inout MemoryUsage) -> Int? {
        var previous = linker ? image.base : page
        #if arch(x86_64)
        var textBase: UInt64 = 0
        #endif
        let ceiling: UInt64
        if linker && image.base == ELFImage.highLinkerBase {
            ceiling = trampoline
        } else {
            ceiling = image.interpreted ? image.interpreterBase : AnonymousMemory.lowerBound
        }
        var count = 0
        for i in 0..<image.phnum {
            guard let segment = image.segment(at: i, in: bytes), segment.memorySize > 0 else { continue }
            let va = segment.address + image.base
            let limit = va + segment.memorySize
            guard va >= previous, limit <= ceiling,
                  segment.flags == 4 || segment.flags == 5 || segment.flags == 6 else { return nil }
            previous = (limit + mask) & ~mask
            let length = previous - (va & ~mask)
            memory.mapped(length)
            #if arch(x86_64)
            // imgact_elf.c selects the last data PT_LOAD, treating the
            // largest executable segment as text. Use text as a fallback.
            if !linker {
                if segment.flags == 5 && length > memory.text {
                    textBase = va & ~mask
                    memory.text = length
                } else {
                    memory.dataBase = va & ~mask
                    memory.data = length
                }
            }
            #else
            if !linker && segment.flags == 5 { memory.text = max(memory.text, length) }
            if !linker && segment.flags == 6 { memory.data += length }
            #endif
            count += Int(length / page)
            if segment.flags == 4 || segment.flags == 5 {
                let start = Int(segment.offset)
                let data = bytes.extracting(start..<(start + Int(segment.fileSize)))
                count -= ImagePages(va, segment.flags == 5 ? 5 : 1, data)?.count ?? 0
            }
        }
        #if arch(x86_64)
        if !linker && memory.dataBase == 0 {
            memory.dataBase = textBase
            memory.data = memory.text
        }
        #endif
        return count
    }

    static func load(_ image: ELFImage, _ bytes: Span<UInt8>,
                     linker: ELFImage? = nil, library: Span<UInt8>? = nil) -> Bool {
        loadWithUsage(image, bytes, linker: linker, library: library) != nil
    }

    // Collect accounting in the loader's existing segment walk. No page
    // table scans are required on a context switch, fork, or getrusage.
    static func loadWithUsage(_ image: ELFImage, _ bytes: Span<UInt8>,
                              linker: ELFImage? = nil, library: Span<UInt8>? = nil,
                              stackLimit: UInt64? = nil) -> MemoryUsage? {
        changingTranslations()
        var memory = MemoryUsage()
        if SMP.count > 1 { SMP.requireWriter() }
        let requested = stackLimit ?? ProcessResources.initialStack
        guard requested <= ProcessResources.maximumStack else { return nil }
        memory.stack = max(UInt64(InitialStack.maximumBytes), (requested + mask) & ~mask)
        let stack = stackTop - memory.stack
        memory.mapped(memory.stack + page) // stack plus signal trampoline
        guard let pages = required(image, bytes, linker: false, memory: &memory) else { return nil }
        let codeSize = trampoline_length()
        guard codeSize > 0, codeSize <= page else { return nil }
        var needed = pages + Int((stackTop - stack) / page) + 1
        if let linker {
            guard image.interpreted, image.interpreterBase == linker.base, !linker.interpreted,
                  let library, let extra = required(linker, library, linker: true, memory: &memory) else { return nil }
            needed += extra
        }
        guard needed <= free || needed <= free + committedPages() else { return nil }
        discard(leaves)
        #if arch(arm64)
        RAM.zero(guardMap, guardBytes)
        #endif
        #if arch(x86_64)
        install(image, bytes, dataBase: memory.dataBase)
        #else
        install(image, bytes)
        #endif
        if let linker, let library { install(linker, library) }
        // Only the argument block needs eager writable kernel access.
        precondition(InitialStack.maximumBytes <= stackTop - stack && InitialStack.maximumBytes % Int(page) == 0)
        let args = stackTop - UInt64(InitialStack.maximumBytes)
        mapZero(stack, args, 3)
        map(args, stackTop, 3)
        map(trampoline, trampoline + page, 5)
        flush_tlb()
        RAM.copy(from: trampoline_address(), to: alias + trampoline, count: codeSize)
        #if arch(arm64)
        clean_code(alias + trampoline, page)
        #endif
        sync_code()
        return memory
    }

    private static func install(_ image: ELFImage, _ bytes: Span<UInt8>, dataBase: UInt64 = 0) {
        for i in 0..<image.phnum {
            guard let segment = image.segment(at: i, in: bytes), segment.memorySize > 0 else { continue }
            let va = segment.address + image.base
            let limit = (va + segment.memorySize + mask) & ~mask
            let prot = 1 | (UInt64(segment.flags) & 2) | (UInt64(segment.flags) & 1) << 2
            let start = Int(segment.offset)
            let data = bytes.extracting(start..<(start + Int(segment.fileSize)))
            // Only the page containing the end of file data needs eager
            // zero filling. Reserve full writable BSS pages on the zero
            // page with the same per-page COW budget as anonymous memory.
            let fileLimit = (va + segment.fileSize + mask) & ~mask
            let tag = prot == 3 && va & ~mask == dataBase ? heap : 0
            if prot == 3 && limit - fileLimit >= 16 * page {
                mapZero(fileLimit, limit, prot, tag: tag)
                mapBytes(va, fileLimit, prot, data, direct: nil, tag: tag)
            } else {
                mapBytes(va, limit, prot, data, direct: ImagePages(va, prot, data), tag: tag)
            }
        }
    }

    // Leave the unused part of large stacks and malloc arenas untouched.
    // A read sees zeros. The first user store or kernel copyout materializes
    // a private page through the same checked path as a forked mapping.
    private static func mapZero(_ start: UInt64, _ limit: UInt64, _ prot: UInt64, tag: UInt64 = 0) {
        precondition(prot == 0 || prot == 1 || prot == 3)
        var va = start
        while va < limit {
            unsafe frames.reserveZero()
            bind(slot(va), zeroPage, prot, inherit: tag)
            va += page
        }
    }

    private static func map(_ start: UInt64, _ limit: UInt64, _ prot: UInt64, tag: UInt64 = 0) {
        var va = start
        while va < limit {
            let pa = acquire()
            RAM.zero(pa, page)
            #if arch(arm64)
            if prot == 5 && tag & anonymous != 0 { clean_code(pa, page) }
            #endif
            bind(slot(va), pa, prot, inherit: tag)
            va += page
        }
    }

    static func prepare(_ executable: Executable, _ path: StaticString, _ arg: StaticString?,
                        _ second: StaticString?) -> UInt64? {
        let base = stackTop - UInt64(InitialStack.maximumBytes)
        return RAM.edit(alias + base, InitialStack.maximumBytes) { bytes in
            InitialStack.make(&bytes, base: base, image: executable.image, canary: executable.canary,
                              program: path, argument: arg, second: second)
        }
    }

    static func prepare(_ executable: Executable, _ args: ExecArguments) -> UInt64? {
        let base = stackTop - UInt64(InitialStack.maximumBytes)
        return RAM.edit(alias + base, InitialStack.maximumBytes) { bytes in
            InitialStack.make(&bytes, base: base, image: executable.image, canary: executable.canary, arguments: args)
        }
    }

    // Check every leaf before a fixed overlay. A file segment may replace
    // only a reservation. MAP_FIXED anonymous memory can additionally
    // discard private scratch pages, including pages hidden by mprotect.
    private static func mappingLimit(_ address: UInt64, _ count: UInt64, replacing: Bool,
                                     anonymousOverlay: Bool = false,
                                     backed: (Bool) -> Void = { _ in }) -> UInt64? {
        guard address >= AnonymousMemory.lowerBound, address & mask == 0, count > 0,
              inTables(address, count) else { return nil }
        #if !XFCE || !PACKAGES
        guard address < AnonymousMemory.upperBound, count <= AnonymousMemory.upperBound - address else { return nil }
        #endif
        let limit = (address + count + mask) & ~mask
        #if XFCE || NATIVE_DISK
        if address < AnonymousMemory.highStart && limit > trampoline { return nil }
        #endif
        var va = address
        while va < limit {
            let bits = RAM.get(slot(va))
            if !replacing {
                guard bits == 0 else { return nil }
            } else if bits != UserPage.guardEntry && bits != uncommitted {
                let old = RAM.get(slot(va) + tableBytes)
                guard anonymousOverlay, bits != 0,
                      old & (anonymous | heap | external) == anonymous else { return nil }
                backed(charged(old))
            }
            va += page
        }
        #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
        if limit > stackTop && limit <= end {
            let bound = boundWord(leaves)
            RAM.set(bound, max(RAM.get(bound), limit / page))
        }
        #endif
        return limit
    }

    static func reserveGuard(_ address: UInt64, _ count: UInt64) -> Bool {
        changingTranslations()
        guard let limit = mappingLimit(address, count, replacing: false) else { return false }
        reserve(address, limit, marker: UserPage.guardEntry)
        return true
    }

    private static func reserve(_ address: UInt64, _ limit: UInt64, marker: UInt64) {
        var va = address
        while va < limit {
            RAM.set(slot(va), marker)
            va += page
        }
    }

    // The caller holds the only live translation lease for this VM and
    // prevents new leases. The pool ticket protects ownership, never a
    // TLB invalidation, zero fill, page table walk or user access.
    static func privateMap(_ vm: Int, _ address: UInt64, _ count: UInt64, _ prot: UInt64) -> Bool {
        guard leaves == base(vm), let limit = mappingLimit(address, count, replacing: false)
        else { return false }
        let n = Int((limit - address) / page)
        #if !XFCE || !PACKAGES
        if n < 16 {
            var pages = InlineArray<16, UInt64>(repeating: 0)
            guard SMP.framePool({
                guard unsafe frames.free >= n else { return false }
                for i in 0..<n { pages[i] = acquire() }
                return true
            }) else { return false }
            for i in 0..<n {
                RAM.zero(pages[i], page)
                bind(slot(address + UInt64(i) * page), pages[i], prot, inherit: anonymous)
            }
            flush_tlb()
            return true
        }
        #endif
        guard SMP.framePool({
            guard unsafe frames.free >= n else { return false }
            unsafe frames.reserveZero(n)
            return true
        }) else { return false }
        SMP.started(.translations)
        var va = address
        while va < limit {
            bind(slot(va), zeroPage, prot, inherit: anonymous)
            va += page
        }
        flush_tlb()
        SMP.finished(.translations)
        return true
    }

    static func privateFault(_ vm: Int, _ address: UInt64) -> Bool {
        guard address >= AnonymousMemory.lowerBound, address < AnonymousMemory.upperBound,
              leaves == base(vm), inTables(address, 1) else { return false }
        let leaf = slot(address), bits = RAM.get(leaf), backing = RAM.get(leaf + tableBytes)
        guard bits & (copyOnWrite | wired | sharedReadOnly) == copyOnWrite, codeTag(bits) == 0,
              backing & (addressMask | anonymous | heap | external | UserPage.executable | 1) ==
                zeroPage | anonymous | 1, permits(bits, writing: false) || pendingZero(bits)
        else { return false }
        let pa = SMP.framePool {
            unsafe frames.releaseZero()
            return acquire()
        }
        RAM.zero(pa, page)
        RAM.set(leaf, 0)
        RAM.set(leaf + tableBytes, 0)
        flush_page(address, alias + address)
        bind(leaf, pa, 3, inherit: backing)
        flush_page(address, alias + address)
        return true
    }

    static func privateChange(_ vm: Int, _ address: UInt64, _ count: UInt64, _ prot: UInt64?) -> Bool {
        guard address >= AnonymousMemory.lowerBound, address & mask == 0,
              address < AnonymousMemory.upperBound, count <= AnonymousMemory.upperBound - address,
              leaves == base(vm), inTables(address, count) else { return false }
        let limit = (address + count + mask) & ~mask
        #if XFCE || NATIVE_DISK
        if address < AnonymousMemory.highStart && limit > trampoline { return false }
        #endif
        // A fork can share a currently read-only page. Its alias alone
        // cannot prove that a later promotion to read/write is safe.
        var batch = InlineArray<32, Int>(repeating: -1)
        var va = address
        while va < limit {
            var n = 0
            while va < limit && n < batch.count {
                let leaf = slot(va), bits = RAM.get(leaf)
                let backing = RAM.get(leaf + tableBytes), pa = backing & addressMask
                guard bits != 0, bits != uncommitted, bits != UserPage.guardEntry,
                      bits & (sharedReadOnly | wired) == 0, codeTag(bits) == 0,
                      backing & (anonymous | heap | external | UserPage.executable | 1) == anonymous | 1
                else { return false }
                if pa != zeroPage {
                    guard inPool(pa), bits & copyOnWrite == 0, backing != readProtected(backing)
                    else { return false }
                    batch[n] = frameIndex(pa)
                    n += 1
                }
                va += page
            }
            if n > 0 && !SMP.framePool({
                for i in 0..<n where unsafe !frames.exclusiveWritable(batch[i]) { return false }
                return true
            }) { return false }
        }
        // Nothing below this point can fail. Break both mappings before
        // handing a frame back to another CPU. Keep the PA in an invalid PTE.
        SMP.started(.translations)
        va = address
        while va < limit {
            let leaf = slot(va)
            RAM.set(leaf, UserPage.inaccessible)
            if prot == nil {
                RAM.set(leaf + tableBytes, RAM.get(leaf + tableBytes) & ~UInt64(1))
                #if arch(arm64)
                clearGuard(leaf)
                #endif
            }
            va += page
        }
        flush_tlb()
        SMP.finished(.translations)
        va = address
        while va < limit {
            var n = 0
            while va < limit && n < batch.count {
                let leaf = slot(va), backing = RAM.get(leaf + tableBytes), pa = backing & addressMask
                if let prot {
                    RAM.set(leaf, pa == zeroPage && prot != 0 ?
                        zeroEntry(prot, backing) : mappedEntry(leaf, pa, prot))
                } else {
                    RAM.set(leaf, 0)
                    RAM.set(leaf + tableBytes, 0)
                    batch[n] = pa == zeroPage ? -1 : frameIndex(pa)
                    n += 1
                }
                va += page
            }
            if n > 0 {
                SMP.framePool {
                    for i in 0..<n {
                        if batch[i] < 0 { unsafe frames.releaseZero() }
                        else { unsafe frames.release(batch[i]) }
                    }
                }
            }
        }
        if prot != nil { flush_tlb() }
        return true
    }

    static func populate(_ address: UInt64, _ count: UInt64, _ prot: UInt64) -> Bool {
        installMapping(address, count, prot, nil, replacing: false)
    }

    #if arch(x86_64)
    // FreeBSD sys/vm/vm_unix.c kern_break. The heap normally starts
    // below the mmap arena, so do not relax mmap's address constraints.
    static func resizeBreak(_ address: UInt64, usage: inout MemoryUsage,
                            resources: borrowing ProcessResources, wireFuture: Bool) -> ResultCode {
        changingTranslations()
        let base = usage.dataBase
        guard base >= page, base < trampoline, base & mask == 0,
              usage.data <= trampoline - base, usage.data & mask == 0 else { return .error(12) }
        let old = base + usage.data
        let new = (address &+ mask) & ~mask // unsigned round_page, as in kern_break
        if new < base || new == old { return .value(old) }
        if new > old {
            let length = new - old
            let lockLimit = resources.lockLimit
            guard new <= trampoline, new - base <= resources.dataLimit,
                  length <= resources.virtualLimit, usage.virtual <= resources.virtualLimit - length,
                  length / page <= free, !wireFuture || canWire(length, limit: lockLimit)
            else { return .error(12) }
            var va = old
            while va < new {
                guard RAM.get(slot(va)) == 0 else { return .error(12) }
                va += page
            }
            mapZero(old, new, 3, tag: heap | anonymous)
            flush_tlb()
            if wireFuture { wireMapped(old, length) }
            usage.mapped(length)
        } else {
            // munmap may have punched holes in the heap. Preflight every
            // leaf before releasing any frame, including COW reservations.
            // Preserve unrelated mappings installed into a hole.
            var va = new, removed: UInt64 = 0
            while va < old {
                let leaf = slot(va)
                if RAM.get(leaf) != 0 {
                    guard RAM.get(leaf + tableBytes) & heap != 0 else { return .error(12) }
                    removed += page
                }
                va += page
            }
            guard removed <= usage.virtual, removed <= usage.resident else { return .error(12) }
            va = new
            while va < old {
                let leaf = slot(va)
                if RAM.get(leaf) != 0 {
                    release(leaf)
                    usage.unmapped(resident: true)
                }
                va += page
            }
            flush_tlb()
        }
        usage.data = new - base
        return .value(new)
    }
    #endif

    // A guard has only the guardEntry bit. A backed leaf also carries
    // either a hardware valid bit or UserPage.inaccessible, so this bit
    // can independently cap MAP_SHARED access to read-only release data.
    private static let sharedReadOnly = UserPage.guardEntry

    #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
    // A separate exec often maps the same library at the same address.
    // Compare complete file pages against read-only snapshots only. No
    // inode, path, cached pointer or checksum authorizes a page reuse.
    // Restricting matches to the same VA keeps one owner per process.
    private static func matchingLibrary(_ address: UInt64, _ limit: UInt64,
                                        _ prot: UInt64, _ bytes: Span<UInt8>) -> UInt64? {
        let first = address / page
        let last = limit / page
        candidates: for i in 0..<Int(pidMax) {
            let table = base(i)
            guard table != leaves, pageCount(table) >= last else { continue }
            let source = table + first * 8 + tableBytes
            for j in 0..<(last - first) {
                let old = RAM.get(source + j * 8)
                let pa = old & addressMask
                guard (old & UserPage.executable != 0) == (prot == 5),
                      old & external == 0, sealed(pa) else { continue candidates }
                let start = Int(j * page)
                let part = bytes.extracting(start..<(start + Int(page)))
                if !RAM.read(pa, Int(page), { part.zfsEquals($0) }) { continue candidates }
            }
            return source
        }
        return nil
    }
    #endif

    // rtld first reserves an address interval with MAP_GUARD, then
    // overlays private file segments and zero-filled BSS using MAP_FIXED.
    static func installMapping(_ address: UInt64, _ count: UInt64, _ prot: UInt64,
                               _ data: Span<UInt8>?, replacing: Bool, shared: Bool = false,
                               removed: (UInt64) -> Void = { _ in },
                               outOfMemory: () -> Void = {}) -> Bool {
        changingTranslations()
        var prior: UInt64 = 0
        var refunded = 0
        #if XFCE && PACKAGES
        // File-backed overlays may replace an extended guard reservation.
        // Sparse ownership is checked independently by the syscall layer.
        guard address < end || address >= AnonymousMemory.extendedStart || (data == nil && replacing)
        else { return false }
        #endif
        guard UserPage.allows(prot, alias: 0) || prot == 5,
              let limit = mappingLimit(address, count, replacing: replacing,
                                       anonymousOverlay: data == nil, backed: { charged in
                  prior += page
                  if charged { refunded += 1 }
              }) else { return false }
        let pages = Int((limit - address) / page)
        if let data {
            if shared {
                guard prot <= 1, pages <= (data.count + 4095) / 4096 else { return false }
            }
            let bytes = data.extracting(0..<min(Int(limit - address), data.count))
            let direct = ImagePages(address, prot, bytes)
            #if (XFCE && PACKAGES) || (NATIVE_DISK && !XFCE)
            let snapshot = address < end && limit <= end && direct == nil &&
                           (prot == 1 || prot == 5) && bytes.count >= page
            let full = UInt64(bytes.count) & ~mask
            if snapshot, let source = matchingLibrary(address, address + full, prot, bytes) {
                guard pages - Int(full / page) <= free else { outOfMemory(); return false }
                // The preflight and installation run without yielding. A
                // partial final page still gets private zero-padded storage.
                for j in 0..<(full / page) {
                    let pa = RAM.get(source + j * 8) & addressMask
                    unsafe frames.retainReadOnly(frameIndex(pa))
                    let leaf = slot(address + j * page)
                    bind(leaf, pa, prot)
                    RAM.set(leaf + tableBytes, readProtected(RAM.get(leaf + tableBytes)))
                }
                mapBytes(address + full, limit, prot, bytes.extracting(Int(full)..<bytes.count), direct: nil)
            } else {
                guard pages - (direct?.count ?? 0) <= free else { outOfMemory(); return false }
                mapBytes(address, limit, prot, bytes, direct: direct)
                if snapshot {
                    for j in 0..<(full / page) {
                        let alias = slot(address + j * page) + tableBytes
                        let backing = RAM.get(alias)
                        unsafe frames.seal(frameIndex(backing & addressMask))
                        RAM.set(alias, readProtected(backing))
                    }
                    flush_tlb()
                }
            }
            #else
            guard pages - (direct?.count ?? 0) <= free else { return false }
            mapBytes(address, limit, prot, bytes, direct: direct)
            #endif
            if shared {
                var va = address
                while va < limit {
                    let leaf = slot(va)
                    RAM.set(leaf, RAM.get(leaf) | sharedReadOnly)
                    va += page
                }
            }
            if prot == 5 { sync_code() }
        } else {
            let needed = prot == 0 ? 0 : pages - refunded
            guard needed <= free || reclaim(needed, excluding: address..<limit)
            else { outOfMemory(); return false }
            if prior != 0 {
                // No fallible work remains. Drop both aliases before recycling
                // frames, even if a replacement uses the same physical page.
                var va = address
                while va < limit {
                    let leaf = slot(va)
                    let bits = RAM.get(leaf)
                    if bits != UserPage.guardEntry && bits != uncommitted {
                        #if arch(arm64)
                        clearGuard(leaf)
                        #endif
                        release(leaf)
                    }
                    va += page
                }
                flush_tlb()
                removed(prior)
            }
            if prot == 0 {
                reserve(address, limit, marker: uncommitted)
                return true
            }
            #if XFCE && PACKAGES
            let lazyZero = prot != 5
            #else
            let lazyZero = pages >= 16 && prot != 5
            #endif
            if lazyZero { mapZero(address, limit, prot, tag: anonymous) }
            else { map(address, limit, prot, tag: anonymous) }
            flush_tlb()
            if prot == 5 { sync_code() }
        }
        return true
    }

    // FreeBSD rounds the region outwards. VM queries must never use an
    // unvalidated address to index the page tables, even for a zero length.
    static func queryMapping(_ address: UInt64, _ count: UInt64, flags: UInt64,
                             vector: UInt64?) -> ResultCode {
        guard flags & 3 != 3 else { return .error(22) } // ASYNC and INVALIDATE
        guard inTables(address, max(count, 1)) else { return .error(12) }
        let start = address & ~mask
        let limit = (address + count + mask) & ~mask
        var va = start
        repeat {
            let bits = RAM.get(slot(va))
            guard bits != 0 else { return .error(12) }
            if flags & 2 != 0 && bits & wired != 0 { return .error(16) } // MS_INVALIDATE
            #if GRAPHICS && FRAMEBUFFER
            if RAM.get(slot(va) + tableBytes) & (video | 1) == video { return .error(45) }
            #endif
            va += page
        } while va < limit
        #if PACKAGES
        if vector == nil && flags & 1 == 0 && !Filesystem.sync() { return .error(5) }
        #endif
        #if NATIVE_DISK
        if vector == nil && flags & 1 == 0 && !PosixSHM.syncNative() { return .error(5) }
        #endif
        guard let vector, start < limit else { return .value(0) }
        guard write(vector, (limit - start) / page, { bytes in
            for i in 0..<bytes.count {
                // A PROT_NONE transition preserves a populated page, but
                // must not make an untouched demand-zero page resident.
                let leaf = slot(start + UInt64(i) * page)
                let bits = RAM.get(leaf)
                let hiddenZero = bits == UserPage.inaccessible && RAM.get(leaf + tableBytes) & addressMask == zeroPage
                bytes[i] = bits == UserPage.guardEntry || bits == uncommitted || pendingZero(bits) || hiddenZero ? 0 : 1
            }
        }) else { return .error(14) }
        return .value(0)
    }

    // The user leaf has its own software bit 58, independent of the
    // supervisor alias's anonymous tag. Removing a mapping drops its lock,
    // including on exec and shmdt. Wiring resolves pending reads and
    // writable COW now, before returning to user mode.
    private static let wired: UInt64 = 1 << 58

    static var maxUserWired: UInt64 {
        get { unsafe frames.maxUserWired }
        set { unsafe frames.maxUserWired = newValue }
    }

    private static func wireCount(_ table: UInt64, additional: Bool = false) -> UInt64 {
        func include(_ start: UInt64, _ count: UInt64) -> UInt64 {
            var pages: UInt64 = 0
            for i in 0..<count {
                let bits = RAM.get(start + i * 8)
                if additional ? (bits & wired == 0 && permits(bits, writing: false)) : bits & wired != 0 {
                    pages += 1
                }
            }
            return pages
        }
        var pages = include(table, pageCount(table))
        #if XFCE && PACKAGES
        eachPair(table) { pair, _ in pages += include(pair, 512) }
        #endif
        return pages
    }

    static var lockedBytes: UInt64 { wireCount(leaves) * page }

    // The single CPU checks and installs the locks without yielding.
    // An unlock, unmap, exec or exit may leave a conservative upper bound.
    // Recount all live page tables only before denying a reservation.
    private static func canAddWires(_ pages: UInt64) -> Bool {
        let maximum = maxUserWired
        guard pages <= maximum else { return false }
        if unsafe frames.wireUpperBound <= maximum - pages { return true }
        let actual = userWiredPages
        unsafe frames.wireUpperBound = actual
        return actual <= maximum - pages
    }

    // vm.swap_reserved measures commitments, including untouched zero
    // pages and private COW copies, rather than just occupied swap slots.
    // Each address space owes its own backing after a fork. Exclude
    // shared device aliases, immutable file text and unfunded guard pages.
    static var reservedBytes: UInt64 {
        func include(_ start: UInt64, _ count: UInt64) -> UInt64 {
            var pages: UInt64 = 0
            for i in 0..<count {
                let leaf = start + i * 8
                let backing = RAM.get(leaf + tableBytes)
                if backing == 0 { continue }
                let pa = backing & addressMask
                if backing & (anonymous | heap) != 0 || pa == zeroPage || onSwap(pa) {
                    pages += 1
                } else if charged(backing) {
                    let bits = RAM.get(leaf)
                    if permits(bits, writing: true) || bits & copyOnWrite != 0 { pages += 1 }
                }
            }
            return pages
        }
        var pages: UInt64 = 0
        for i in 0..<Int(pidMax) {
            let table = base(i)
            if !hasTables(table) { continue }
            pages += include(table, pageCount(table))
            #if XFCE && PACKAGES
            eachPair(table) { pair, _ in pages += include(pair, 512) }
            #endif
        }
        return pages * page
    }

    static var userWiredPages: UInt64 {
        if unsafe frames.wireUpperBound == 0 { return 0 }
        var actual: UInt64 = 0
        for i in 0..<Int(pidMax) {
            let table = base(i)
            if hasTables(table) { actual += wireCount(table) }
        }
        return actual
    }

    static func canWireAll() -> Bool { canAddWires(wireCount(leaves, additional: true)) }

    static func canWire(_ length: UInt64, limit: UInt64, additional: UInt64? = nil) -> Bool {
        #if XFCE && PACKAGES
        guard length <= AnonymousMemory.extendedEnd - AnonymousMemory.extendedStart else { return false }
        #else
        guard length <= end else { return false }
        #endif
        let rounded = (length + mask) & ~mask
        // FreeBSD charges the whole requested range at preflight even
        // when some pages are already locked. Locks themselves do not nest.
        return rounded <= limit && rounded / page <= maxUserWired &&
            lockedBytes <= limit - rounded && canAddWires(additional ?? rounded / page)
    }

    private static func wire(_ va: UInt64) {
        let leaf = slot(va)
        #if XFCE && PACKAGES
        if pendingZero(RAM.get(leaf)), !faultZeroRead(va) { preconditionFailure() }
        #endif
        if RAM.get(leaf) & copyOnWrite != 0 {
            // splitWrite consumes the existing reservation, never new quota.
            guard splitWrite(va) else { preconditionFailure() }
        }
        unsafe frames.wireUpperBound += 1
        if let index = privateFrame(leaf) { unsafe frames.pin(index) }
        RAM.set(leaf, RAM.get(leaf) | wired)
    }

    // External object pages are pinned once by SharedPages. The zero
    // page, boot image, optional swap and device aliases live outside
    // the managed frame pool reported by hw.physmem.
    private static func privateFrame(_ leaf: UInt64) -> Int? {
        let backing = RAM.get(leaf + tableBytes), pa = backing & addressMask
        return backing & external == 0 && inPool(pa) ? frameIndex(pa) : nil
    }

    // Bulk wiring skips holes, guard reservations and PROT_NONE. A
    // bulk unlock also reaches pages made inaccessible after wiring.
    private static func setLocks(_ start: UInt64, _ stop: UInt64, unlocking: Bool) {
        var va = start
        while va < stop {
            let leaf = slot(va)
            let bits = RAM.get(leaf)
            if unlocking {
                if bits & wired != 0 {
                    if let index = privateFrame(leaf) { unsafe frames.unpin(index) }
                    RAM.set(leaf, bits & ~wired)
                }
            } else if bits & wired == 0 && permits(bits, writing: false) {
                wire(va)
            }
            va += page
        }
    }

    // Only after a successful, quota-checked mmap or shmat.
    static func wireMapped(_ address: UInt64, _ count: UInt64) {
        changingTranslations()
        precondition(address & mask == 0 && inTables(address, count))
        setLocks(address, (address + count + mask) & ~mask, unlocking: false)
    }

    static func lock(_ address: UInt64, _ count: UInt64, limit: UInt64,
                     unlocking: Bool = false) -> ResultCode {
        changingTranslations()
        let (last, overflow) = address.addingReportingOverflow(count)
        guard !overflow, last <= UInt64.max - mask else { return .error(22) }
        let start = address & ~mask
        let stop = (last + mask) & ~mask
        if start == stop { return .value(0) }
        guard inTables(start, stop - start) else { return .error(12) }
        // Validate the entire interval before modifying a single page.
        var va = start
        var additional: UInt64 = 0
        while va < stop {
            let bits = RAM.get(slot(va))
            guard bits != 0 && (unlocking || permits(bits, writing: false)) else { return .error(12) }
            if bits & wired == 0 { additional += 1 }
            va += page
        }
        guard unlocking || canWire(stop - start, limit: limit, additional: additional) else { return .error(12) }
        setLocks(start, stop, unlocking: unlocking)
        return .value(0)
    }

    static func lockAll(unlocking: Bool) {
        changingTranslations()
        #if XFCE && PACKAGES
        // The low hole stores the leaf tables of high mappings. Resolve
        // COW at their real addresses so both TLB aliases are invalidated.
        setLocks(0, stackTop, unlocking: unlocking)
        setLocks(AnonymousMemory.highStart, end, unlocking: unlocking)
        eachPair(leaves) { _, va in setLocks(va, va + block, unlocking: unlocking) }
        let list = sparseList(leaves)
        for i in 0..<sparseSlots {
            let start = RAM.get(list + i * 8)
            if start != 0 { setLocks(start, start + block, unlocking: unlocking) }
        }
        #else
        setLocks(0, end, unlocking: unlocking)
        #endif
    }

    static func advise(_ address: UInt64, _ count: UInt64, behavior: UInt64) -> ResultCode {
        changingTranslations()
        // MADV_PROTECT is a process attribute handled in Scheduler.
        guard behavior < 10, (count == 0 && address <= end) || inTables(address, count)
        else { return .error(22) }
        if count == 0 { return .value(0) }
        if (behavior == 3 || behavior == 4) && SwapDevice.active && count != 0 {
            var va = address & ~mask
            while va < address + count {
                let leaf = slot(va)
                if behavior == 4 { // MADV_DONTNEED
                    if SwapDevice.remaining == 0 { break }
                    pageOut(leaf)
                } else { // MADV_WILLNEED
                    if free == 0 { break }
                    let pa = RAM.get(leaf + tableBytes) & addressMask
                    if onSwap(pa) { pageIn(leaf, pa) }
                }
                va += page
            }
        }
        guard behavior == 5 else { return .value(0) }
        var va = address & ~mask
        let limit = (address + count + mask) & ~mask
        while va < limit {
            let leaf = slot(va)
            let old = RAM.get(leaf + tableBytes)
            let pa = old & addressMask
            // MADV_FREE can discard anonymous memory only. Never discard an
            // ELF page, private file data, guard, trampoline or device page.
            if old & (anonymous | external | UserPage.executable) == anonymous && pa != zeroPage &&
               RAM.get(leaf) & wired == 0 && (!onSwap(pa) || free > 0) {
                let bits = RAM.get(leaf)
                let prot: UInt64 = bits == UserPage.inaccessible ? 0 :
                    (permits(bits, writing: true) || bits & copyOnWrite != 0 ? 3 : 1)
                release(leaf)
                flush_page(va, alias + va)
                unsafe frames.reserveZero()
                bind(leaf, zeroPage, prot, inherit: old)
                if codeTag(bits) != 0 { RAM.set(leaf, RAM.get(leaf) | codeTag(bits)) }
                flush_page(va, alias + va)
            }
            va += page
        }
        return .value(0)
    }

    private static func needsPrivateCopy(_ pa: UInt64) -> Bool {
        Platform.inImage(pa) || (sealed(pa) && (unsafe frames.shared(frameIndex(pa))))
    }

    // Changing RLIMIT_STACK adjusts access to the main stack. Keep
    // contents when shrinking, including COW state inherited across fork.
    // No frame reservations are needed above the default stack until a
    // process explicitly asks for more space.
    static func resizeStack(from old: UInt64, to new: UInt64, usage: inout MemoryUsage) -> Bool {
        changingTranslations()
        guard old <= ProcessResources.maximumStack, new <= ProcessResources.maximumStack else { return false }
        let previous = (old + mask) & ~mask
        let next = (new + mask) & ~mask
        if previous == next { return true }
        guard previous <= usage.stack, usage.stack <= ProcessResources.maximumStack else { return false }
        let grow = max(usage.stack, next) - usage.stack
        guard grow / page <= free else { return false }
        let high = min(max(previous, next), usage.stack)
        let low = min(previous, next)
        if high > low && !change(stackTop - high, high - low, next > previous ? 3 : 0, stack: true) {
            return false
        }
        if grow > 0 {
            mapZero(stackTop - next, stackTop - usage.stack, 3)
            flush_tlb()
            usage.stack = next
            usage.mapped(grow)
        }
        return true
    }

    static func change(_ address: UInt64, _ count: UInt64, _ prot: UInt64?, stack: Bool = false,
                       failure: (UInt64) -> Void = { _ in }, committed: (UInt64) -> Void = { _ in },
                       removed: (Bool) -> Void = { _ in }) -> Bool {
        changingTranslations()
        #if !XFCE || !PACKAGES
        guard stack || (address < AnonymousMemory.upperBound && count <= AnonymousMemory.upperBound - address)
        else { return false }
        #endif
        // FreeBSD vm_map_delete skips holes. A previous partial unmap may
        // have returned one or more whole slices to the pair pool.
        #if XFCE && PACKAGES
        // PCRE2 checks an existing RWX reservation with mprotect before
        // using it. Only a range already tagged as a private code cache
        // has that logical permission. Retain each page's current RW/RX
        // state and the fault-driven transitions between them.
        if prot == 7 {
            guard address >= page, address & mask == 0, count > 0,
                  inTables(address, count) else { return false }
            var cursor = address
            while cursor < address + count {
                guard codeTag(RAM.get(slot(cursor))) != 0 else { return false }
                cursor += page
            }
            return true
        }
        let highUnmap = prot == nil && address >= AnonymousMemory.extendedStart && addressRange(address, count)
        #else
        let highUnmap = false
        #endif
        guard address >= page, highUnmap || inTables(address, count),
              address & mask == 0, count > 0,
              prot == nil || prot == 0 || prot == 1 || prot == 3 || prot == 5 else { return false }
        let limit = (address + count + mask) & ~mask
        if address < AnonymousMemory.lowerBound && prot != 1 {
            // FreeBSD rtld requests RW on the main program's still-writable
            // RELRO pages before resolving IFUNCs. Accept an unchanged range
            // without weakening text, sealed RELRO or copy-on-write mappings.
            return prot == 3 && limit <= AnonymousMemory.lowerBound &&
                accessible(address, count, writing: true)
        }
        #if XFCE || NATIVE_DISK
        if !stack && address < AnonymousMemory.highStart && limit > trampoline { return false }
        #endif
        var va = address
        var newBytes: UInt64 = 0
        if prot == nil && !highUnmap {
            // Extended slices can hold only private mappings and guards.
            while va < limit {
                // System V uses shmdt on the entire attachment. POSIX
                // mappings follow normal page-granular munmap semantics.
                if let index = sharedFrame(RAM.get(slot(va) + tableBytes)),
                   !PosixSHM.access({ $0.owns(index) }) { return false }
                va += page
            }
        } else if let prot {
            var copies = 0
            while va < limit {
                let bits = RAM.get(slot(va))
                guard bits != 0 else { return false }
                let backing = RAM.get(slot(va) + tableBytes)
                if prot & 2 != 0 && bits != UserPage.guardEntry && bits & sharedReadOnly != 0 {
                    failure(13)
                    return false
                }
                if prot == 3 && backing & (external | 1) == (external | 1) &&
                   readProtected(backing) == backing && !privateFile(backing) {
                    failure(13)
                    return false
                }
                if bits == uncommitted && prot != 0 {
                    newBytes += page
                    copies += 1
                } else if (prot == 3 && needsPrivateCopy(backing & addressMask)) ||
                          (prot == 5 && onSwap(backing & addressMask)) {
                    copies += 1
                }
                guard copies <= free else { failure(12); return false }
                #if GRAPHICS && FRAMEBUFFER
                if backing & (video | 1) == video && (prot == 5 || (prot == 3 && backing & videoWrite == 0)) {
                    return false
                }
                #endif
                // FreeBSD vm_map_protect skips regular guard entries.
                if bits != UserPage.guardEntry && bits != uncommitted && !UserPage.allows(prot, alias: backing) {
                    // FreeBSD runtimes switch private scratch pages between
                    // RW and RX. Never allow both, or promote an image, heap,
                    // device, shared page or special fork mapping this way.
                    guard backing & (anonymous | heap | external | UserPage.zeroOnFork) == anonymous,
                          bits & sharedReadOnly == 0, prot == 5 || prot == 3 else { return false }
                }
                va += page
            }
        }
        va = address
        while va < limit {
            if prot == nil {
                #if XFCE && PACKAGES
                if highUnmap && RAM.get(sparseEntry(va)) == 0 {
                    va = (va & ~(block - 1)) + block
                    continue
                }
                #endif
                #if arch(arm64)
                clearGuard(slot(va))
                #endif
                let bits = RAM.get(slot(va))
                if bits != 0 {
                    removed(bits != UserPage.guardEntry && bits != uncommitted)
                    release(slot(va))
                }
            } else if RAM.get(slot(va)) != UserPage.guardEntry && RAM.get(slot(va)) != uncommitted {
                // Executable pages must remain in normal frames.
                if prot == 5 {
                    let pa = RAM.get(slot(va) + tableBytes) & addressMask
                    if onSwap(pa) { pageIn(slot(va), pa) }
                }
                #if arch(arm64)
                // Clean before removing write access and invalidate the
                // instruction cache once, after publishing all new leaves.
                if prot == 5 && RAM.get(slot(va) + tableBytes) & anonymous != 0 {
                    clean_code(alias + va, page)
                }
                #endif
                // Retain software tags through break-before-make.
                let tags = RAM.get(slot(va)) & (wired | sharedReadOnly)
                RAM.set(slot(va), tags | UserPage.inaccessible)
                // Break the supervisor mapping too before changing its PA.
                if prot == 3 {
                    let backing = slot(va) + tableBytes
                    let old = RAM.get(backing)
                    if needsPrivateCopy(old & addressMask) { RAM.set(backing, old & ~UInt64(1)) }
                }
            }
            va += page
        }
        #if XFCE && PACKAGES
        if prot == nil && address >= AnonymousMemory.extendedStart { trimPairs(address, limit) }
        #endif
        flush_tlb()
        if let prot {
            if newBytes != 0 { committed(newBytes) }
            va = address
            while va < limit {
                if RAM.get(slot(va)) == uncommitted {
                    if prot == 5 {
                        map(va, va + page, prot, tag: anonymous)
                    } else if prot != 0 {
                        unsafe frames.reserveZero()
                        bind(slot(va), zeroPage, prot, inherit: anonymous)
                    }
                } else if RAM.get(slot(va)) != UserPage.guardEntry {
                    let backing = RAM.get(slot(va) + tableBytes)
                    let pa = backing & addressMask
                    let locked = RAM.get(slot(va)) & wired != 0
                    // Promotion can split a shared page. Drop the old
                    // pin before wire() resolves and pins the new PA.
                    if locked, let index = privateFrame(slot(va)) { unsafe frames.unpin(index) }
                    if pa == zeroPage && (prot == 1 || prot == 3) {
                        RAM.set(slot(va) + tableBytes, backing & ~UserPage.executable)
                        RAM.set(slot(va), zeroEntry(prot, backing))
                    } else if prot == 3 && privateFile(backing) {
                        RAM.set(slot(va), entry(pa, 1) | copyOnWrite)
                    } else if prot == 3 && backing & external == 0 {
                        // A read-only mapping may have been shared at fork.
                        // Restore both writable views immediately if exclusive.
                        if needsPrivateCopy(pa) {
                            let fresh = acquire()
                            RAM.copy(from: pa, to: fresh, count: page)
                            if sealed(pa) { unsafe frames.release(frameIndex(pa)) }
                            bind(slot(va), fresh, prot, inherit: backing)
                        } else if unsafe !onSwap(pa) && frames.shared(frameIndex(pa)) {
                            RAM.set(slot(va) + tableBytes, backing & ~UserPage.executable)
                            RAM.set(slot(va), entry(pa, 1) | copyOnWrite)
                        } else {
                            if sealed(pa) { unsafe frames.unseal(frameIndex(pa)) }
                            bind(slot(va), pa, prot, inherit: backing)
                        }
                    } else {
                        if prot == 5 && backing & anonymous != 0 {
                            RAM.set(slot(va) + tableBytes, readProtected(backing | UserPage.executable))
                        }
                        let marker = RAM.get(slot(va)) & sharedReadOnly
                        RAM.set(slot(va), marker | mappedEntry(slot(va), pa, prot))
                    }
                    if locked { wire(va) }
                }
                va += page
            }
            flush_tlb()
            if prot == 5 { sync_code() }
        }
        return true
    }

    static func executable(_ address: UInt64) -> Bool {
        guard inTables(address, 1) else { return false }
        let bits = RAM.get(slot(address))
        #if arch(x86_64)
        return permits(bits, writing: false) && bits & nx == 0
        #else
        return address & 3 == 0 && permits(bits, writing: false) && bits & uxn == 0
        #endif
    }

    static func accessible(_ va: UInt64, _ count: UInt64, writing: Bool = false, reading: Bool = false) -> Bool {
        guard inTables(va, count) else { return false }
        var current = va
        while current < va + count {
            #if GRAPHICS && FRAMEBUFFER
            if RAM.get(slot(current) + tableBytes) & (video | 1) == video { return false }
            #endif
            let pte = RAM.get(slot(current))
            if !permits(pte, writing: writing && pte & copyOnWrite == 0 && codeTag(pte) == 0) { return false }
            #if XFCE && PACKAGES
            if reading && pendingZero(pte) && !faultZeroRead(current) { return false }
            #endif
            current = (current & ~mask) + page
        }
        return true
    }

    // Keep INHERIT_ZERO with its mapping. A subsequent munmap drops the
    // flag, so a new mapping at the same virtual address inherits normally.
    static func inheritZero(_ va: UInt64, _ count: UInt64) -> Bool {
        changingTranslations()
        guard va >= AnonymousMemory.lowerBound, va & mask == 0, count > 0,
              accessible(va, count) else { return false }
        #if XFCE || NATIVE_DISK
        if va < AnonymousMemory.highStart && va + count > trampoline { return false }
        #endif
        var address = va
        while address < va + count {
            guard RAM.get(slot(address)) & sharedReadOnly == 0, codeTag(RAM.get(slot(address))) == 0,
                  RAM.get(slot(address) + tableBytes) & (UserPage.executable | external) == 0 else { return false }
            address += page
        }
        address = va
        while address < va + count {
            let backing = slot(address) + tableBytes
            RAM.set(backing, RAM.get(backing) | UserPage.zeroOnFork)
            address += page
        }
        return true
    }

    static func string<T>(_ va: UInt64, limit: UInt64 = page, tooLong: T? = nil,
                          _ body: (Span<UInt8>) -> T) -> T? {
        guard inTables(va, 1), limit <= end else { return nil }
        var count: UInt64 = 0
        while count < limit {
            let length = min(limit - count, page - ((va + count) & mask))
            guard let found = read(va + count, length, { bytes in
                for i in 0..<bytes.count where bytes[i] == 0 { return i }
                return -1
            }) else { return nil }
            if found >= 0 { return read(va, count + UInt64(found), body) }
            count += length
        }
        return tooLong
    }

    // Use the same overlap-safe freestanding memmove for both directions.
    // Keep the unsafe conversion here and limit both pointers to the spans.
    static func copy(_ data: Span<UInt8>, into output: inout MutableSpan<UInt8>, at offset: Int = 0) {
        precondition(offset >= 0 && offset <= output.count - data.count)
        guard !data.isEmpty else { return }
        output.withUnsafeMutableBufferPointer { destination in
            data.withUnsafeBufferPointer { source in
                let target = unsafe UnsafeMutableRawPointer(destination.baseAddress!.advanced(by: offset))
                unsafe target.copyMemory(from: source.baseAddress!, byteCount: source.count)
            }
        }
    }

    // The directory read grant excludes mapping mutations, and this CPU
    // still owns the returning thread's root and translation lease. This
    // path must neither allocate nor fault. Check every page before the
    // first store, falling back for COW, shared views and lazy mappings.
    private static func resident(_ vm: Int, _ address: UInt64, _ count: Int,
                                 reading: Bool) -> Bool {
        guard count > 0, leaves == base(vm), inTables(address, UInt64(count)) else { return false }
        #if PACKAGES && XFCE
        guard address < AnonymousMemory.sparseStart else { return false }
        #endif
        var va = address
        while va < address + UInt64(count) {
            let entry = slot(va)
            let pte = RAM.get(entry)
            let shadow = RAM.get(entry + tableBytes)
            guard !pendingZero(pte), permits(pte, writing: !reading),
                  pte & (UserPage.inaccessible | sharedReadOnly | copyOnWrite) == 0,
                  codeTag(pte) == 0, inPool(pte & addressMask),
                  shadow & addressMask == pte & addressMask,
                  shadow & (external | UserPage.executable) == 0 else { return false }
            #if arch(x86_64)
            guard shadow & 1 == 1, reading || shadow & 2 != 0 else { return false }
            #else
            guard shadow & 3 == 3, reading || shadow & readOnly == 0 else { return false }
            #endif
            va = (va & ~mask) + page
        }
        return true
    }

    static func residentInput(_ vm: Int, _ address: UInt64, _ count: Int,
                              _ body: (Span<UInt8>) -> Void) -> Bool {
        guard resident(vm, address, count, reading: true) else { return false }
        RAM.read(alias + address, count, body)
        return true
    }

    static func residentOutput(_ vm: Int, _ address: UInt64, _ count: Int,
                               _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard resident(vm, address, count, reading: false) else { return false }
        RAM.edit(alias + address, count, body)
        return true
    }

    #if !STORAGE || PACKAGES
    static func transferResident(vm: Int, address: UInt64, payload: Int, count: Int,
                                 writingFile: Bool) -> Bool {
        guard resident(vm, address, count, reading: writingFile) else { return false }
        #if PACKAGES
        precondition(payload >= 0 && payload <= PackagePayload.size - count)
        let file = PackagePayload.base + UInt64(payload)
        #else
        let file = VolatilePayload.address(payload, count)
        #endif
        let user = alias + address
        RAM.copy(from: writingFile ? user : file, to: writingFile ? file : user, count: UInt64(count))
        return true
    }
    #endif

    static func read<T>(_ va: UInt64, _ count: UInt64, _ body: (Span<UInt8>) -> T) -> T? {
        guard accessible(va, count, reading: true) else { return nil }
        return RAM.read(alias + va, Int(count), body)
    }

    static func write(_ va: UInt64, _ count: UInt64, _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        guard accessible(va, count, writing: true) else { return false }
        // Kernel copyout bypasses the user's PTE. Validate the whole
        // range first, then privatize every page before lending the span.
        var current = va
        while current < va + count {
            let bits = RAM.get(slot(current))
            #if XFCE && PACKAGES
            if codeTag(bits) != 0 && executable(current & ~mask) {
                guard codeFault(current, writing: true) else { return false }
            }
            #endif
            if bits & copyOnWrite != 0 && !splitWrite(current) { return false }
            current = (current & ~mask) + page
        }
        RAM.edit(alias + va, Int(count), body)
        return true
    }

    // ptrace(PT_IO) writes to a stopped child's mapped page. A debugger may
    // replace an instruction in RX text, but the release image and another
    // process's library snapshot must never be changed. Make a private page
    // first and keep its original user protection. The caller splits writes
    // at page boundaries and restores the tracer's address space afterward.
    static func debugWrite(_ va: UInt64, _ count: UInt64,
                           _ body: (inout MutableSpan<UInt8>) -> Void) -> Bool {
        changingTranslations()
        guard count > 0, count <= page - (va & mask),
              accessible(va, count, reading: true) else { return false }
        let pageVA = va & ~mask
        let leaf = slot(pageVA)
        let bits = RAM.get(leaf)
        let backing = RAM.get(leaf + tableBytes)
        let old = backing & addressMask
        guard backing & external == 0 || privateFile(backing) else { return false }
        var local = false
        if inPool(old), backing & anonymous != 0, !sealed(old) {
            local = unsafe !frames.shared(frameIndex(old))
        }
        let target: UInt64
        if local {
            target = old
        } else {
            guard free > 0 else { return false }
            let fresh = acquire()
            RAM.copy(from: old, to: fresh, count: page)
            let prot: UInt64 = executable(pageVA) ? 5 :
                (permits(bits, writing: true) || bits & copyOnWrite != 0 ? 3 : 1)
            let locked = bits & wired != 0
            release(leaf)
            flush_page(pageVA, alias + pageVA)
            bind(leaf, fresh, prot, inherit: anonymous)
            if codeTag(bits) != 0 { RAM.set(leaf, RAM.get(leaf) | codeTag(bits)) }
            if locked { wire(pageVA) }
            flush_page(pageVA, alias + pageVA)
            target = fresh
        }
        RAM.edit(target + (va & mask), Int(count), body)
        #if arch(arm64)
        clean_code(alias + pageVA, page)
        #endif
        sync_code()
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
