// boot1.efi sets the loaded image's device to the selected filesystem.
// Never scan unrelated disks or pass firmware services to the running OS.
#pragma once
#include "efi.h"

#if defined(__x86_64__)
#define ELF_ABI __attribute__((sysv_abi))
#else
#define ELF_ABI
#endif

typedef struct {
    BootServices *bs;
    Block *io;
    uint64_t sectors;
    uint32_t id;
} Partition;

typedef uint64_t (ELF_ABI *Transfer)(uint64_t, uint64_t, uint64_t, uint64_t);
typedef uint64_t (ELF_ABI *Populate)(uint64_t, uint64_t, Transfer);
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
    return ((Populate)NATIVE_ENTRY)((uintptr_t)p, p->sectors, transfer);
}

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
