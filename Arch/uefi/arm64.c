// QEMU virt presents the machine description in the EFI configuration
// table. The existing EL1 entry expects a copy at the start of RAM.
#include "efi.h"

extern _Noreturn void enter_arm64(uint64_t kernel_end, uint64_t volume_end);
static const uintptr_t start = 0x40000000;
static const uintptr_t entry = 0x40200000;
static const uintptr_t volume = 0x80000000;
#ifdef XFCE_PACKAGES
enum { pages = 6 << 18 };
#else
enum { pages = 2 << 18 };
#endif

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
    if (level != 4 || !kernel.size || kernel.size > 0x44000000 - entry)
        return unsupported(system, L"SwiftBSD: need EL1 and a kernel fitting below the page tables.\r\n");
    const uint8_t *dtb = device_tree(system);
    if (!dtb || big32(dtb) != 0xd00dfeed)
        return unsupported(system, L"SwiftBSD: missing EFI device tree. Set acpi=off on QEMU virt.\r\n");
    size_t length = big32(dtb + 4);
    if (length < 40 || length > entry - start)
        return unsupported(system, L"SwiftBSD: invalid EFI device tree size.\r\n");
    if (!reserve(bs, start, pages))
        return unsupported(system, L"SwiftBSD: kernel RAM overlaps firmware. Check guest RAM size.\r\n");

    if (system->console) system->console->print(system->console, L"SwiftBSD: loading BASE.IMG\r\n");
    const uint16_t *error = load_base(image, bs, (uint8_t *)volume, 183);
    if (error) {
        bs->release(start, pages);
        return unsupported(system, error);
    }
    for (size_t i = 0; i < length; ++i) ((uint8_t *)start)[i] = dtb[i];
    for (size_t i = 0; i < kernel.size; ++i) ((uint8_t *)entry)[i] = kernel.bytes[i];
    if (system->console) system->console->print(system->console, L"SwiftBSD: UEFI ARM64\r\n");

    // Use the reserved scratch region above the kernel. Only GetMemoryMap
    // and ExitBootServices are valid after the first exit attempt.
    for (unsigned retry = 0; retry < 3; ++retry) {
        size_t size = 1 << 20, key, stride;
        uint32_t version;
        Status status = bs->memory_map(&size, (void *)0x47000000, &key, &stride, &version);
        if (status) {
            if (!retry) {
                bs->release(start, pages);
                return status;
            }
            break;
        }
        status = bs->exit_boot_services(image, key);
        if (!status) enter_arm64(entry + kernel.size, volume + BASE_BYTES);
        if (status != 0x8000000000000002ULL) break;
    }
    for (;;) __asm__ volatile("wfi");
}
