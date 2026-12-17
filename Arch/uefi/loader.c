// EFI x64 uses the Microsoft ABI. Only the firmware interfaces used here
// are declared. Table offsets follow the UEFI System and Boot Services tables.
#include <stdint.h>
#include <stddef.h>

typedef uint64_t Status;
typedef struct Console {
    void *reset;
    Status (*print)(struct Console *, const uint16_t *);
} Console;
typedef struct {
    uint64_t header_and_tpl[5];
    Status (*allocate)(unsigned, unsigned, size_t, uint64_t *);
    Status (*release)(uint64_t, size_t);
    Status (*memory_map)(size_t *, void *, size_t *, size_t *, uint32_t *);
    void *unused[21];
    Status (*exit_boot_services)(void *, size_t);
    void *get_next_monotonic_count;
    Status (*stall)(size_t);
} BootServices;
typedef struct {
    uint64_t unused[8];
    Console *console;
    void *error_handle, *error_output, *runtime;
    BootServices *boot;
} SystemTable;

_Static_assert(offsetof(SystemTable, boot) == 96, "EFI_SYSTEM_TABLE");
_Static_assert(offsetof(BootServices, exit_boot_services) == 232, "EFI_BOOT_SERVICES");
_Static_assert(offsetof(BootServices, stall) == 248, "EFI_STALL");

extern const struct {
    const uint8_t *bytes;
    size_t size;
} kernel;
extern int cpu_supported(void);
extern int com1_present(void);
extern int entropy_available(void);
extern _Noreturn void enter_kernel(uint64_t root, uint64_t entry);

enum { base = 0x10000000, limit = 0x28000000, pages = (limit - base) / 4096 };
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

// A firmware boot manager may clear the display immediately on return.
static Status unsupported(SystemTable *system, const uint16_t *message) {
    if (system->console) {
        system->console->print(system->console, message);
        system->boot->stall(3000000);
    }
    return 0x8000000000000003ULL; // EFI_UNSUPPORTED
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

    // AllocateAddress, EfiLoaderData. This must succeed for the entire fixed
    // arena before we write any kernel, page table or user memory.
    uint64_t start = base;
    Status status = bs->allocate(2, 2, pages, &start);
    if (status != 0) {
        if (out) out->print(out, L"SwiftBSD: need free RAM from 256 to 640 MiB\r\n");
        return status;
    }
    for (size_t i = 0; i < kernel.size; ++i)
        ((uint8_t *)start)[i] = kernel.bytes[i];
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
        status = bs->memory_map(&size, (void *)0x17000000, &key, &stride, &version);
        if (status != 0) {
            if (!retry) {
                bs->release(start, pages);
                return status;
            }
            break;
        }
        status = bs->exit_boot_services(image, key);
        if (status == 0) enter_kernel((uintptr_t)root, start);
        if (status != invalid_key) break;
    }
    // Firmware may already be partially shut down. Do not call it again.
    for (;;) __asm__ volatile("cli; hlt");
}
