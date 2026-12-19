// QEMU virt presents the machine description in the EFI configuration
// table. The existing EL1 entry expects a copy at the start of RAM.
#include "efi.h"
#ifdef NATIVE_ROOT
#include "native.h"
#endif

extern _Noreturn void enter_arm64(uint64_t kernel_end, uint64_t volume_end);
static const uintptr_t start = 0x40000000;
static const uintptr_t entry = 0x40200000;
static const uintptr_t volume = 0x80000000;
#ifdef XFCE_PACKAGES
enum { pages = 6 << 18 };
#else
enum { pages = 2 << 18 };
#endif

// Some EDK2 builds use 0x44000000..0x47ffffff for boot services.
// It becomes the kernel's page table arena only after ExitBootServices.
// Reserve both sides individually and put GetMemoryMap in the high part.
enum {
    tables = 0x44000000, scratch = 0x48000000, map_size = 1 << 20,
    low_pages = (tables - 0x40000000) >> 12,
    high_pages = pages - ((scratch - 0x40000000) >> 12)
};

static void release_ram(BootServices *bs) {
#if defined(NATIVE_ROOT) && defined(FULL_BASE) && !defined(XFCE_PACKAGES)
    release_frames(bs);
#endif
    bs->release(scratch, high_pages);
    release_kernel(bs, start, low_pages);
}

static int reclaimable(const uint8_t *map, size_t size, size_t stride) {
    typedef struct {
        uint32_t type, pad;
        uint64_t first, virtual_start, count, attributes;
    } Descriptor;
    if (size > map_size || stride < sizeof(Descriptor) ||
        stride % _Alignof(Descriptor) || size % stride) return 0;
    // EDK2 lists RAM in physical order. Require gap-free coverage by
    // boot services code/data or conventional write-back RAM. Never
    // reclaim runtime, ACPI, MMIO or reserved pages.
    uint64_t next = tables;
    for (size_t i = 0; i < size; i += stride) {
        const Descriptor *d = (const Descriptor *)(map + i);
        if (d->first >= scratch) continue;
        if ((d->first & 4095) || d->count > (UINT64_MAX - d->first) >> 12) return 0;
        uint64_t end = d->first + (d->count << 12);
        if (end <= tables) continue;
        if (d->first != next || end > scratch ||
            (d->type != 3 && d->type != 4 && d->type != 7) ||
            !(d->attributes & 8) || (d->attributes >> 63)) return 0;
        next = end;
    }
    return next == scratch;
}

static uint32_t big32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3];
}

static const uint8_t *device_tree(const SystemTable *system) {
    // EFI_DTB_TABLE_GUID
    const Guid dtb = {0xb1b621d5, 0xf19c, 0x41a5, {0x83,0x0b,0xd9,0x15,0x2c,0x69,0xaa,0xe0}};
    for (size_t i = 0; i < system->count; i++) {
        const struct Config *table = &system->tables[i];
        if (table->guid.a != dtb.a || table->guid.b != dtb.b || table->guid.c != dtb.c)
            continue;
        unsigned j = 0;
        while (j < 8 && table->guid.d[j] == dtb.d[j]) ++j;
        if (j == 8) return table->data;
    }
    return NULL;
}

Status efi_main(void *image, SystemTable *system) {
    BootServices *bs = system->boot;
    uint64_t level;
    __asm__ volatile("mrs %0, CurrentEL" : "=r"(level));
    if (level != 4 || !kernel.size || kernel.size > tables - entry)
        return unsupported(system, L"SwiftBSD: need EL1 and a kernel fitting below the page tables.\r\n");
    const uint8_t *dtb = device_tree(system);
    if (!dtb || big32(dtb) != 0xd00dfeed)
        return unsupported(system, L"SwiftBSD: missing EFI device tree. Set acpi=off on QEMU virt.\r\n");
    size_t length = big32(dtb + 4);
    if (length < 40 || length > entry - start)
        return unsupported(system, L"SwiftBSD: invalid EFI device tree size.\r\n");
    if (!reserve_kernel(bs, start, low_pages))
        return unsupported(system, L"SwiftBSD: kernel RAM overlaps firmware.\r\n");
    if (!reserve(bs, scratch, high_pages)) {
        release_kernel(bs, start, low_pages);
        return unsupported(system, L"SwiftBSD: high RAM unavailable. Check guest RAM size.\r\n");
    }

#ifndef NATIVE_ROOT
    if (system->console) system->console->print(system->console, L"SwiftBSD: loading BASE.IMG\r\n");
    const uint16_t *error = load_base(image, bs, (uint8_t *)volume, 183);
    if (error) {
        release_ram(bs);
        return unsupported(system, error);
    }
#endif
    for (size_t i = 0; i < length; ++i) ((uint8_t *)start)[i] = dtb[i];
    for (size_t i = 0; i < kernel.size; ++i) ((uint8_t *)entry)[i] = kernel.bytes[i];
#ifdef NATIVE_ROOT
#if defined(FULL_BASE) && !defined(XFCE_PACKAGES)
    grow_frames(bs);
    find_usb(bs);
#endif
    if (!native_load(system, image, entry, tables)) {
        release_ram(bs);
        return unsupported(system, L"SwiftBSD: cannot load installed userland.\r\n");
    }
#endif
#if defined(NATIVE_ROOT) && defined(FULL_BASE)
    size_t volume_size = *(const uint32_t *)(volume + 8);
#else
    size_t volume_size = BASE_BYTES;
#endif
    if (system->console) system->console->print(system->console, L"SwiftBSD: UEFI ARM64\r\n");

    // Use the reserved scratch region above the kernel. Only GetMemoryMap
    // and ExitBootServices are valid after the first exit attempt.
    for (unsigned retry = 0; retry < 3; ++retry) {
        size_t size = map_size, key, stride;
        uint32_t version;
        Status status = bs->memory_map(&size, (void *)scratch, &key, &stride, &version);
        if (status || !reclaimable((const uint8_t *)scratch, size, stride)) {
            if (retry) break;
            release_ram(bs);
            if (status) return status;
            return unsupported(system, L"SwiftBSD: page table RAM unavailable.\r\n");
        }
        status = bs->exit_boot_services(image, key);
        if (!status) enter_arm64(entry + kernel.size, volume + volume_size);
        if (status != 0x8000000000000002ULL) break;
    }
    for (;;) __asm__ volatile("wfi");
}
