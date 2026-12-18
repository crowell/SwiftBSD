#include "efi.h"

extern int cpu_supported(void);
extern int com1_present(void);
extern int entropy_available(void);
extern _Noreturn void enter_kernel(uint64_t root, uint64_t entry, uint64_t ram);

#ifdef XFCE_PACKAGES
// Match the EFI layout in Kernel/Memory.swift. Leave the firmware and
// ACPI allocations near the top of low RAM untouched.
#define LOW_LIMIT 0x90000000U
#else
#define LOW_LIMIT 0x28000000U
#endif
enum { base = 0x10000000, pages = (LOW_LIMIT - base) / 4096 };
static uint64_t *const root = (uint64_t *)0x16000000;

// Identity-map the low GiB and, if distinct, the GiB containing enter_kernel.
// Firmware can relocate the EFI image above 4 GiB on a large machine.
static void map_gib(uint64_t address) {
    size_t i = (address >> 39) & 511;
    size_t j = (address >> 30) & 511;
    uint64_t *pdpt = root + (i ? 1024 : 512);
    uint64_t *pd = root + (address ? 2048 : 1536);
    root[i] = (uintptr_t)pdpt | 3;
    pdpt[j] = (uintptr_t)pd | 3;
    for (size_t k = 0; k < 512; ++k)
        pd[k] = (address + (k << 21)) | 0x83;
}

#ifdef FULL_BASE
// The preloaded SBF1 image is outside both the kernel arena and the PE.
#ifdef XFCE_PACKAGES
// The volume lies inside [base, LOW_LIMIT). Reserve two high GiB of frames
// followed by the 752 MiB cache in a single allocation above the PCI gap.
enum { volume = 0x48000000, extra_pages = (2048 + 752) * 256 };
static const uint64_t extra_address = 4ULL << 30;
_Static_assert(volume + (1U << 30) <= LOW_LIMIT, "volume exceeds low reservation");
#else
enum { volume = 0x40000000, extra_address = volume, extra_pages = (1 << 30) / 4096 };
#endif

#endif

// Count loader code/data, boot services code/data and conventional RAM,
// matching FreeBSD's EFI physical map. Do not count MMIO or PCI holes.
// Descriptors may have a larger stride than the version 1 layout.
static uint64_t memory_bytes(const uint8_t *map, size_t size, size_t stride) {
    typedef struct {
        uint32_t type, pad;
        uint64_t start, virtual_start, pages, attributes;
    } Descriptor;
    if (!size || size > (1 << 20) || stride < sizeof(Descriptor) ||
        stride % _Alignof(Descriptor) || size % stride) return 0;
    uint64_t pages = 0;
    for (size_t i = 0; i < size; i += stride) {
        const Descriptor *d = (const Descriptor *)(map + i);
        if ((d->type >= 1 && d->type <= 4) || d->type == 7) {
            if (d->pages > (UINT64_MAX >> 12) - pages) return 0;
            pages += d->pages;
        }
    }
    return pages << 12;
}

Status efi_main(void *image, SystemTable *system) {
    const Status invalid_key = 0x8000000000000002ULL;
    BootServices *bs = system->boot;
    Console *out = system->console;
    if (!cpu_supported() || kernel.size == 0 || kernel.size > 0x04000000) {
        return unsupported(system, L"SwiftBSD: need x64 with NX, 4-level paging, kernel <= 64 MiB.\r\n");
    }

    // Report missing boot prerequisites while firmware can still display
    // the cause on screen. A USB serial adapter is not a guest COM1 port.
    if (!com1_present()) {
        return unsupported(system, L"SwiftBSD: enable a 16550-compatible COM1 at 0x3f8 (115200 8N1).\r\n");
    }
    if (!entropy_available()) {
        return unsupported(system, L"SwiftBSD: enable CPU RDRAND support for FreeBSD user programs.\r\n");
    }

    if (!reserve(bs, base, pages)) {
#ifdef XFCE_PACKAGES
        return unsupported(system, L"SwiftBSD: need free RAM from 256 to 2304 MiB.\r\n");
#else
        return unsupported(system, L"SwiftBSD: need free RAM from 256 to 640 MiB.\r\n");
#endif
    }
#ifdef FULL_BASE
    if (!reserve(bs, extra_address, extra_pages)) {
        bs->release(base, pages);
#ifdef XFCE_PACKAGES
        return unsupported(system, L"SwiftBSD: need free RAM from 4096 to 6896 MiB.\r\n");
#else
        return unsupported(system, L"SwiftBSD: need free RAM from 1 to 2 GiB for BASE.IMG.\r\n");
#endif
    }
    if (out) out->print(out, L"SwiftBSD: loading BASE.IMG\r\n");
    const uint16_t *error = load_base(image, bs, (uint8_t *)volume, 62);
    if (error) {
        bs->release(extra_address, extra_pages);
        bs->release(base, pages);
        return unsupported(system, error);
    }
#endif
    for (size_t i = 0; i < kernel.size; ++i)
        ((uint8_t *)base)[i] = kernel.bytes[i];
    for (size_t i = 0; i < 5 * 512; ++i)
        root[i] = 0;
    map_gib(0);
    uint64_t high = (uintptr_t)enter_kernel & ~0x3fffffffULL;
    if (high) map_gib(high);

    if (out) out->print(out, L"SwiftBSD: UEFI x64\r\n");
    // Use reserved scratch space so no allocation invalidates the map key.
    // Once ExitBootServices is attempted, only obtain a new key and retry.
    for (unsigned retry = 0; retry < 3; ++retry) {
        size_t size = 1 << 20, key, stride;
        uint32_t version;
        Status status = bs->memory_map(&size, (void *)0x17000000, &key, &stride, &version);
        if (status != 0) {
            if (!retry) {
#ifdef FULL_BASE
                bs->release(extra_address, extra_pages);
#endif
                bs->release(base, pages);
                return status;
            }
            break;
        }
        uint64_t ram = memory_bytes((void *)0x17000000, size, stride);
        if (!ram) break;
        status = bs->exit_boot_services(image, key);
        if (status == 0) enter_kernel((uintptr_t)root, base, ram);
        if (status != invalid_key) break;
    }
    // Firmware may already be partially shut down. Do not call it again.
    for (;;) __asm__ volatile("cli; hlt");
}
