// boot1.efi sets the loaded image's device to the selected filesystem.
// Never scan unrelated disks or pass firmware services to the running OS.
#pragma once
#include "efi.h"

#if defined(__x86_64__)
#define ELF_ABI __attribute__((sysv_abi))
#else
#define ELF_ABI
#endif

// The login image and its first 512 MiB of frames are mandatory. Grow
// the contiguous bank in 128 MiB steps only when EFI actually grants it.
// The arm64 loader already owns [0xb0000000, 0xc0000000).
static size_t native_extension, native_high;
static uint64_t usb_bar, usb_selector;
#if defined(FULL_BASE) && !defined(XFCE_PACKAGES)
#ifdef __x86_64__
#define EXTENSION_BASE 0x70000000ULL
enum { included_pages = 0 };
#else
#define EXTENSION_BASE 0xc0000000ULL
enum { included_pages = 256 * 256 };
#endif
static void grow_frames(BootServices *bs) {
    size_t n = 1024 * 256 - included_pages;
    while (n && !reserve(bs, EXTENSION_BASE, n)) n -= 128 * 256;
    native_extension = included_pages + n;
    // Q35 can move RAM above the PCI hole. On ARM virt, VMs with
    // more than 3 GiB also have RAM beyond the 4 GiB boundary.
    // Stay below the supervisor alias at 6 GiB. Never infer the bank
    // size from installed RAM or touch pages EFI has not granted.
    // Adjacent EFI descriptors need not support one large allocation.
    const size_t step = 128 * 256;
    native_high = 0;
    while (native_high < 2048 * 256 - native_extension &&
           reserve(bs, (4ULL << 30) + (native_high << 12), step))
        native_high += step;
}

static void release_frames(BootServices *bs) {
    if (native_extension > included_pages)
        bs->release(EXTENSION_BASE, native_extension - included_pages);
    native_extension = 0;
    while (native_high) {
        native_high -= 128 * 256;
        bs->release((4ULL << 30) + (native_high << 12), 128 * 256);
    }
}
#endif

typedef struct {
    BootServices *bs;
    Block *io;
    uint64_t sectors;
    uint32_t id;
} Partition;

typedef uint64_t (ELF_ABI *Transfer)(uint64_t, uint64_t, uint64_t, uint64_t);
typedef uint64_t (ELF_ABI *Populate)(uint64_t, uint64_t, Transfer, uint64_t, uint64_t, uint64_t, uint64_t);
extern uint64_t on_boot_stack(uintptr_t, uint64_t (*)(Partition *), Partition *);

static uint64_t ELF_ABI transfer(uint64_t context, uint64_t sector, uint64_t dst, uint64_t bytes) {
    // Metadata and data spans do not have to satisfy the device's IoAlign.
    static _Alignas(4096) uint8_t bounce[128 * 1024];
    Partition *p = (Partition *)context;
    if (!bytes || bytes > sizeof(bounce) || bytes % 512 ||
        sector >= p->sectors || bytes / 512 > p->sectors - sector) return 1;
    // UFS inodes, indirect pointers and directory records are revisited
    // during every path walk. Cache only individual sectors. Large file
    // reads bypass this table. The EFI image handles one partition once.
    enum { count = 4096 };
    static uint64_t tags[count];
    static uint8_t sectors[count][512];
    unsigned index = (sector ^ (sector >> 12)) & (count - 1);
    if (!p->io->media->present || p->io->media->id != p->id) return 1;
    if (bytes == 512 && tags[index] == sector + 1) {
        p->bs->copy((void *)dst, sectors[index], bytes);
        return 0;
    }
    Status status = p->io->read(p->io, p->id, sector, bytes, bounce);
    if (status) return 1;
    if (bytes == 512) {
        p->bs->copy(sectors[index], bounce, bytes);
        tags[index] = sector + 1;
    }
    p->bs->copy((void *)dst, bounce, bytes);
    return 0;
}

static uint64_t populate(Partition *p) {
    return ((Populate)NATIVE_ENTRY)((uintptr_t)p, p->sectors, transfer, native_extension, usb_bar, usb_selector, native_high);
}

typedef struct PciIO {
    void *operations[6];
    Status (*read)(struct PciIO *, unsigned, uint32_t, size_t, void *);
    void *other[7];
    Status (*location)(struct PciIO *, size_t *, size_t *, size_t *, size_t *);
    void *attributes;
    Status (*bar)(struct PciIO *, uint8_t, uint64_t *, void **);
} PciIO;
_Static_assert(offsetof(PciIO, bar) == 128, "EFI_PCI_IO_PROTOCOL.GetBarAttributes");

#if defined(FULL_BASE) && !defined(XFCE_PACKAGES)
// Record only QEMU's emulated input controller. A USB redirection xHCI
// may also exist on q35. Its built-in EHCI owns the direct inputs.
static void find_usb(BootServices *bs) {
    static const Guid pci = {0x4cf5b200,0x68b8,0x4ca5,{0x9e,0xec,0xb2,0x3e,0x3f,0x50,0x02,0x9a}};
    size_t count;
    void **handles;
    if (bs->locate_handles(2, &pci, NULL, &count, &handles) || !handles) return;
    for (size_t i = 0; i < count; ++i) {
        void *p;
        if (bs->handle_protocol(handles[i], &pci, &p) || !p) continue;
        PciIO *io = p;
        uint32_t cfg[12];
        size_t segment, bus, slot, function;
        if (io->read(io, 2, 0, 12, cfg) ||
            io->location(io, &segment, &bus, &slot, &function) ||
            segment || bus > 255 || slot > 31 || function > 7) continue;
        int ehci = 0;
#ifdef __x86_64__
        ehci = cfg[0] == 0x293a8086 && cfg[11] == 0x11001af4 && cfg[2] >> 8 == 0x0c0320;
#endif
        if (!ehci && ((cfg[0] != 0x000d1b36 && cfg[0] != 0x01941033) ||
                      cfg[2] >> 8 != 0x0c0330 || usb_bar)) continue;
        uint64_t base = cfg[4] & ~15U;
        if ((cfg[4] & 15) == 4) base |= (uint64_t)cfg[5] << 32;
        else if (cfg[4] & 15) continue;
        if (base < 0x10000000 || base >= (1ULL << 48) || (base & (ehci ? 4095 : 16383))) continue;
        usb_bar = base;
        usb_selector = (ehci ? 0x10000 : 0) | (bus << 8) | (slot << 3) | function;
        // The built-in Q35 controller is 00:1d.7. An extra EHCI for
        // USB redirection can appear before it in the handle list.
        if (ehci && !bus && slot == 0x1d && function == 7) break;
    }
    bs->free_pool(handles);
}
#endif

#ifdef __x86_64__
// Copy only the endpoint selected by boot1.efi. An EFI PCI I/O handle
// identifies the right segment and BDF even behind a PCIe bridge. Never
// enumerate other ports or carry a firmware pointer past ExitBootServices.
static void boot_endpoint(BootServices *bs, void *device, const Media *media) {
    static const Guid path = {0x09576e91,0x6d3f,0x11d2,{0x8e,0x39,0,0xa0,0xc9,0x69,0x72,0x3b}};
    static const Guid pci = {0x4cf5b200,0x68b8,0x4ca5,{0x9e,0xec,0xb2,0x3e,0x3f,0x50,0x02,0x9a}};
    // Reserved just beyond the bootstrap page tables and BootConsole.
    // IntelDisk.swift decodes these immutable firmware records.
    uint8_t *record = (uint8_t *)0x16006000;
    bs->fill(record, 128, 0);
    void *rest, *controller, *handle;
    size_t segment, bus, slot, function;
    if (media->read_only || media->removable ||
        bs->handle_protocol(device, &path, &rest) || !rest ||
        bs->locate_path(&pci, &rest, &controller) || !controller || !rest ||
        bs->handle_protocol(controller, &pci, &handle) || !handle) return;
    PciIO *io = handle;
    if (io->location(io, &segment, &bus, &slot, &function) ||
        segment || bus > 255 || slot > 31 || function > 7) return;
    const uint8_t *node = rest;
    if (node[0] == 3) {
        int sata = node[1] == 0x12 && node[2] == 10;
        int nvme = node[1] == 0x17 && node[2] == 16;
        if ((!sata && !nvme) || node[3]) return;
        // Copy the ACPI QWord address descriptor for the register BAR.
        void *address;
        if (io->bar(io, sata ? 5 : 0, NULL, &address) || !address) return;
        const uint8_t *resource = address;
        if (resource[0] == 0x8a && resource[1] == 43 && resource[2] == 0)
            bs->copy(record + 72, resource, 46);
        bs->free_pool(address);
        bs->copy(record + 8, node, node[2]);
        node += node[2];
    }
    // HD() followed immediately by the end of the hardware device path.
    if (node[0] != 4 || node[1] != 1 || node[2] != 42 || node[3] ||
        node[42] != 0x7f || node[43] != 0xff || node[44] != 4 || node[45]) return;
    bs->copy(record + 24, node, 42);
    record[0] = bus;
    record[1] = (slot << 3) | function;
    record[2] = 1;
}
#endif

static int native_load(SystemTable *system, void *image, uintptr_t entry, uintptr_t top) {
    static const Guid loaded = {0x5b1b31a1,0x9562,0x11d2,{0x8e,0x3f,0,0xa0,0xc9,0x69,0x72,0x3b}};
    static const Guid block = {0x964e5b21,0x6459,0x11d2,{0x8e,0x39,0,0xa0,0xc9,0x69,0x72,0x3b}};
    BootServices *bs = system->boot;
    Console *out = system->console;
    void *handle;
    if (bs->handle_protocol(image, &loaded, &handle) || !handle) return 0;
    LoadedImage *app = handle;
    if (bs->handle_protocol(app->device, &block, &handle) || !handle) return 0;
    Block *io = handle;
    Media *m = io->media;
    if (!m || !m->present || !m->partition || m->block != 512 || m->last == UINT64_MAX ||
        m->align > 4096 || (m->align & (m->align - 1))) return 0;
    Partition p = {bs, io, m->last + 1, m->id};
#ifdef __x86_64__
    boot_endpoint(bs, app->device, m);
#endif
    if (out) out->print(out, L"SwiftBSD: reading boot partition\r\n");
    if (kernel.size > top - entry - (8 << 20)) return 0;
    bs->fill((void *)(entry + kernel.size), top - entry - kernel.size, 0);
#ifdef __aarch64__
    uint64_t ctr;
    __asm__ volatile("mrs %0, ctr_el0" : "=r"(ctr));
    for (uintptr_t i = entry; i < entry + (2 << 20); i += 4ul << ((ctr >> 16) & 15))
        __asm__ volatile("dc cvau, %0" :: "r"(i) : "memory");
    __asm__ volatile("dsb sy\n ic iallu\n dsb sy\n isb" ::: "memory");
#endif
    uint64_t result = on_boot_stack(top, populate, &p);
    if (result != 10 && result != 11) {
        uint16_t text[] = L"SwiftBSD: filesystem error 000000\r\n";
        for (int i = 32; i >= 27; --i, result /= 10) text[i] = '0' + result % 10;
        if (out) out->print(out, text);
        return 0;
    }
    if (out) out->print(out, result == 10 ? L"SwiftBSD: loaded FreeBSD files from UFS2\r\n"
                                          : L"SwiftBSD: loaded FreeBSD files from ZFS\r\n");
    return 1;
}
