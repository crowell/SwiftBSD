#include "efi.h"
#ifdef NATIVE_ROOT
#include "native.h"
#endif

extern int cpu_supported(void);
extern int com1_present(void);
extern int entropy_available(void);
// Copied into the reservation just past the bootstrap page tables. No
// pointers into firmware data survive ExitBootServices. See Memory.swift.
typedef struct {
    uint64_t flags, framebuffer, width, height, stride, ap_page;
    uint32_t cpu_count;
    uint8_t apic_ids[4];
} BootConsole;
_Static_assert(offsetof(BootConsole, cpu_count) == 48 && offsetof(BootConsole, apic_ids) == 52,
               "x86_prepare_ap handoff");
enum { SERIAL = 1, KEYBOARD = 2, RGB = 4 };
extern _Noreturn void enter_kernel(uint64_t root, uint64_t entry, uint64_t ram,
                                   const BootConsole *console);

#ifdef XFCE_PACKAGES
// Match the EFI layout in Kernel/Memory.swift. Leave the firmware and
// ACPI allocations near the top of low RAM untouched.
#define LOW_LIMIT 0x90000000U
#elif defined(NATIVE_ROOT) && defined(FULL_BASE)
// The installed console uses 576 MiB of low frames and a 64 MiB
// table reservation between the kernel arena and the login image.
#define LOW_LIMIT 0x40000000U
#else
#define LOW_LIMIT 0x28000000U
#endif
enum { base = 0x10000000, pages = (LOW_LIMIT - base) / 4096 };
static uint64_t *const root = (uint64_t *)0x16000000;

// EFI_MP_SERVICES_PROTOCOL. Query topology on the BSP only. The firmware
// owns the APs until ExitBootServices; never start a firmware callback.
typedef struct {
    uint64_t apic_id;
    uint32_t flags, package, core, thread, extended_location[6];
} ProcessorInfo;
typedef struct MPServices {
    Status (*counts)(struct MPServices *, size_t *, size_t *);
    Status (*info)(struct MPServices *, size_t, ProcessorInfo *);
} MPServices;

static void processors(BootServices *bs, BootConsole *console) {
    static const Guid guid = {0x3fdda605, 0xa76e, 0x4f46, {0xad,0x29,0x12,0xf4,0x53,0x1b,0x3d,0x08}};
    enum { BSP = 1, ENABLED = 2, HEALTHY = 4 };
    void **handles = NULL;
    size_t count = 0, total = 0, enabled = 0;
    MPServices *mp = NULL;
    if (bs->locate_handles(2, &guid, NULL, &count, &handles) || !handles) return;
    Status status = count == 1 ? bs->handle_protocol(handles[0], &guid, (void **)&mp) : 1;
    bs->free_pool(handles);
    if (status || !mp || !mp->counts || !mp->info || mp->counts(mp, &total, &enabled) ||
        total > 255 || enabled < 2 || enabled > total) return;

    // The kernel's xAPIC map uses eight-bit IDs. Reject duplicate and
    // broadcast IDs, and keep the BSP at logical CPU zero even if the
    // firmware lists it later. An incomplete handoff leaves cpu_count zero.
    uint64_t seen[4] = {0};
    unsigned bsp = 255;
    size_t active = 0;
    for (size_t i = 0; i < total; ++i) {
        ProcessorInfo cpu;
        if (mp->info(mp, i, &cpu)) return;
        if (!(cpu.flags & ENABLED)) continue;
        ++active;
        if (!(cpu.flags & HEALTHY)) continue;
        if (cpu.apic_id >= 255) return;
        unsigned id = (unsigned)cpu.apic_id;
        uint64_t bit = 1ULL << (id % 64);
        if (seen[id / 64] & bit) return;
        seen[id / 64] |= bit;
        if (cpu.flags & BSP) {
            if (bsp != 255) return;
            bsp = id;
        }
    }
    if (bsp == 255 || active != enabled) return;
    console->apic_ids[0] = bsp;
    unsigned n = 1;
    for (unsigned id = 0; id < 255 && n < sizeof(console->apic_ids); ++id)
        if (id != bsp && (seen[id / 64] & (1ULL << (id % 64)))) console->apic_ids[n++] = id;
    console->cpu_count = n;
}

#ifndef SERIAL_ONLY
// Some firmwares put GOP on the display controller, others on ConsoleOutHandle.
typedef struct {
    uint32_t version, width, height, format, masks[4], stride;
} GraphicsInfo;
typedef struct {
    uint32_t maximum, current;
    GraphicsInfo *info;
    size_t info_bytes;
    uint64_t framebuffer, bytes;
} GraphicsMode;
typedef struct Graphics {
    Status (*query_mode)(struct Graphics *, uint32_t, size_t *, GraphicsInfo **);
    Status (*set_mode)(struct Graphics *, uint32_t);
    void *blt;
    GraphicsMode *mode;
} Graphics;

#if defined(NATIVE_ROOT) && defined(FULL_BASE) && !defined(XFCE_PACKAGES)
// UTM's 800x600 surface ends partway through a page. Prefer a mode
// mappable by scfb without exposing bytes beyond the framebuffer. If no
// suitable mode exists the original display remains a text console.
static void prefer_aligned(BootServices *bs, Graphics *g) {
    GraphicsMode *mode = g->mode;
    if (!mode || !mode->info || mode->info_bytes < sizeof(GraphicsInfo) ||
        !g->query_mode || !g->set_mode || mode->maximum > 1024) return;
    if (!(((uint64_t)mode->info->stride * mode->info->height) & 1023)) return;
    uint32_t best = UINT32_MAX;
    uint64_t cost = UINT64_MAX;
    for (uint32_t n = 0; n < mode->maximum; ++n) {
        GraphicsInfo *m = NULL;
        size_t bytes;
        if (g->query_mode(g, n, &bytes, &m) || !m) continue;
        if (bytes >= sizeof(*m) && m->format <= 1 && m->width >= 800 &&
            m->height >= 600 && m->stride >= m->width && m->stride <= 16384) {
            uint64_t pixels = (uint64_t)m->stride * m->height;
            uint64_t score = m->width == 1024 && m->height == 768 ? 0 : pixels;
            if (!(pixels & 1023) && pixels <= (16 << 20) && score < cost) {
                best = n;
                cost = score;
            }
        }
        bs->free_pool(m);
        if (!cost) break;
    }
    if (best != UINT32_MAX) g->set_mode(g, best);
}
#endif
static const Guid gop = {0x9042a9de, 0x23dc, 0x4a38, {0x96,0xfb,0x7a,0xde,0xd0,0x80,0x51,0x6a}};

static int display(BootServices *bs, void *handle, BootConsole *console) {
    void *protocol;
    if (!handle || bs->handle_protocol(handle, &gop, &protocol) || !protocol) return 0;
#if defined(NATIVE_ROOT) && defined(FULL_BASE) && !defined(XFCE_PACKAGES)
    prefer_aligned(bs, protocol);
#endif
    GraphicsMode *mode = ((Graphics *)protocol)->mode;
    if (!mode || !mode->info || mode->info_bytes < sizeof(GraphicsInfo)) return 0;
    GraphicsInfo *info = mode->info;
    // Direct, packed RGBX or BGRX only. Bound the whole visible surface,
    // including line padding, to the kernel's 64 MiB supervisor window.
    if (info->format > 1 || info->width < 640 || info->height < 384 ||
        info->stride < info->width || info->stride > 16384) return 0;
    uint64_t bytes = (uint64_t)info->stride * info->height * 4;
    uint64_t fb = mode->framebuffer;
    if (bytes > mode->bytes || bytes > (64 << 20) || (fb & 4095) ||
        fb < LOW_LIMIT || fb > (1ULL << 48) - bytes) return 0;
#ifdef FULL_BASE
    if (fb < (2ULL << 30) && fb + bytes > (1ULL << 30)) return 0;
#endif
    if (!info->format) console->flags |= RGB;
    console->framebuffer = fb;
    console->width = info->width;
    console->height = info->height;
    console->stride = info->stride;
    return 1;
}

static void find_display(SystemTable *system, BootConsole *console) {
    BootServices *bs = system->boot;
    if (display(bs, system->output_handle, console)) return;
    size_t count;
    void **handles;
    if (bs->locate_handles(2, &gop, NULL, &count, &handles) || !handles) return;
    for (size_t i = 0; i < count; ++i)
        if (display(bs, handles[i], console)) break;
    bs->free_pool(handles);
}
#endif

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
#elif defined(NATIVE_ROOT)
// Reserve the 256 MiB login window and 512 MiB of user frames together.
// Optional frames beyond this range require another EFI reservation.
enum { extra_address = 0x40000000, extra_pages = (256 + 512) * 256 };
// The linked login manifest is a four-byte prefix length followed by
// SBF1. Its read-only pages must end before the second frame bank.
static int login_fits(void) {
    const size_t offset = NATIVE_WORLD - base;
    if (offset > kernel.size || kernel.size - offset < 28) return 0;
    const uint8_t *size = kernel.bytes + offset + 12;
    size_t bytes = size[0] | (size[1] << 8) | (size[2] << 16) | ((size_t)size[3] << 24);
    return bytes >= 24 && bytes <= (256U << 20);
}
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

    BootConsole console = {0};
    if (com1_present()) console.flags |= SERIAL;
#ifdef SERIAL_ONLY
    if (!(console.flags & SERIAL))
        return unsupported(system, L"SwiftBSD: enable a 16550-compatible COM1 at 0x3f8 (115200 8N1).\r\n");
#else
    find_display(system, &console);
#if defined(NATIVE_ROOT) && defined(FULL_BASE) && !defined(XFCE_PACKAGES)
    if (console.framebuffer) find_usb(bs);
#endif
    if (console.framebuffer) {
        // An unconnected i8042 port conventionally reads all ones. This
        // does not establish that a keyboard is physically connected.
        uint8_t status;
        __asm__ volatile("inb $0x64, %0" : "=a"(status));
        if (status != 0xff) console.flags |= KEYBOARD;
    }
    if (!(console.flags & SERIAL)) {
        if (!console.framebuffer)
            return unsupported(system,
                L"SwiftBSD: no usable RGB/BGR GOP display or COM1 at 0x3f8.\r\n"
                L"UTM: select VGA and enable Force PS/2 controller under QEMU.\r\n");
#if defined(NATIVE_ROOT) && defined(FULL_BASE) && !defined(XFCE_PACKAGES)
        if (!usb_bar && !(console.flags & KEYBOARD))
#else
        if (!(console.flags & KEYBOARD))
#endif
            return unsupported(system,
                L"SwiftBSD: no PS/2 controller or COM1 at 0x3f8. No supported USB controller.\r\n"
                L"UTM: enable Force PS/2 controller under QEMU and restart this VM.\r\n");
    }
#endif
    if (!entropy_available()) {
        return unsupported(system, L"SwiftBSD: enable CPU RDRAND support for FreeBSD user programs.\r\n");
    }

    if (!reserve_kernel(bs, base, pages)) {
#ifdef XFCE_PACKAGES
        return unsupported(system, L"SwiftBSD: need free RAM from 256 to 2304 MiB.\r\n");
#elif defined(NATIVE_ROOT) && defined(FULL_BASE)
        return unsupported(system, L"SwiftBSD: need free RAM from 256 to 1024 MiB.\r\n");
#else
        return unsupported(system, L"SwiftBSD: need free RAM from 256 to 640 MiB.\r\n");
#endif
    }
#ifdef FULL_BASE
#if defined(NATIVE_ROOT) && !defined(XFCE_PACKAGES)
    if (!login_fits()) {
        release_kernel(bs, base, pages);
        return unsupported(system, L"SwiftBSD: invalid login manifest or login image exceeds 256 MiB.\r\n");
    }
#endif
    if (!reserve(bs, extra_address, extra_pages)) {
        release_kernel(bs, base, pages);
#ifdef XFCE_PACKAGES
        return unsupported(system, L"SwiftBSD: need free RAM from 4096 to 6896 MiB.\r\n");
#elif defined(NATIVE_ROOT)
        return unsupported(system, L"SwiftBSD: need free RAM from 1024 to 1792 MiB for login and user frames.\r\n");
#else
        return unsupported(system, L"SwiftBSD: need free RAM from 1 to 2 GiB for BASE.IMG.\r\n");
#endif
    }
#ifndef NATIVE_ROOT
    if (out) out->print(out, L"SwiftBSD: loading BASE.IMG\r\n");
    const uint16_t *error = load_base(image, bs, (uint8_t *)volume, 62);
    if (error) {
        bs->release(extra_address, extra_pages);
        release_kernel(bs, base, pages);
        return unsupported(system, error);
    }
#endif
#endif
    for (size_t i = 0; i < kernel.size; ++i)
        ((uint8_t *)base)[i] = kernel.bytes[i];
#ifdef NATIVE_ROOT
#if defined(FULL_BASE) && !defined(XFCE_PACKAGES)
    grow_frames(bs);
#endif
    if (!native_load(system, image, base, 0x14000000)) {
#if defined(FULL_BASE) && !defined(XFCE_PACKAGES)
        release_frames(bs);
#endif
#ifdef FULL_BASE
        bs->release(extra_address, extra_pages);
#endif
        release_kernel(bs, base, pages);
        return unsupported(system, L"SwiftBSD: cannot load installed userland.\r\n");
    }
#endif
    for (size_t i = 0; i < 5 * 512; ++i)
        root[i] = 0;
    map_gib(0);
    uint64_t high = (uintptr_t)enter_kernel & ~0x3fffffffULL;
    if (high) map_gib(high);
    BootConsole *handoff = (BootConsole *)(root + 5 * 512);
    // SIPI vectors can address only conventional low memory. This page
    // is optional. Reserve it before the final memory map, never reuse
    // firmware-owned pages, and fall back to the boot CPU if unavailable.
    uint64_t trampoline = 0x9ffff;
    if (!bs->allocate(1, 1, 1, &trampoline)) { // AllocateMaxAddress, EfiLoaderCode
        if (trampoline >= 0x1000 && trampoline <= 0x9f000 && !(trampoline & 4095))
            console.ap_page = trampoline;
        else
            bs->release(trampoline, 1);
    }
    if (console.ap_page) processors(bs, &console);
    *handoff = console;

    if (out) out->print(out, L"SwiftBSD: UEFI x64\r\n");
    // Use reserved scratch space so no allocation invalidates the map key.
    // Once ExitBootServices is attempted, only obtain a new key and retry.
    for (unsigned retry = 0; retry < 3; ++retry) {
        size_t size = 1 << 20, key, stride;
        uint32_t version;
        Status status = bs->memory_map(&size, (void *)0x17000000, &key, &stride, &version);
        if (status != 0) {
            if (!retry) {
                if (console.ap_page) bs->release(console.ap_page, 1);
#if defined(NATIVE_ROOT) && defined(FULL_BASE) && !defined(XFCE_PACKAGES)
                release_frames(bs);
#endif
#ifdef FULL_BASE
                bs->release(extra_address, extra_pages);
#endif
                release_kernel(bs, base, pages);
                return status;
            }
            break;
        }
        uint64_t ram = memory_bytes((void *)0x17000000, size, stride);
        if (!ram) break;
        status = bs->exit_boot_services(image, key);
        if (status == 0) enter_kernel((uintptr_t)root, base, ram, handoff);
        if (status != invalid_key) break;
    }
    // Firmware may already be partially shut down. Do not call it again.
    for (;;) __asm__ volatile("cli; hlt");
}
