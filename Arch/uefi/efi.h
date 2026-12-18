// EFI x64 and AArch64 have the same 64-bit firmware table layout.
#pragma once
#include <stdint.h>
#include <stddef.h>

typedef uint64_t Status;
typedef struct {
    uint32_t a;
    uint16_t b, c;
    uint8_t d[8];
} Guid;
typedef struct Console {
    void *reset;
    Status (*print)(struct Console *, const uint16_t *);
} Console;
typedef struct {
    uint64_t header_and_tpl[5];
    Status (*allocate)(unsigned, unsigned, size_t, uint64_t *);
    Status (*release)(uint64_t, size_t);
    Status (*memory_map)(size_t *, void *, size_t *, size_t *, uint32_t *);
    void *unused[11];
    Status (*handle_protocol)(void *, const Guid *, void **);
    void *unused2[9];
    Status (*exit_boot_services)(void *, size_t);
    void *get_next_monotonic_count;
    Status (*stall)(size_t);
} BootServices;
typedef struct {
    uint64_t unused[8];
    Console *console;
    void *error_handle, *error_output, *runtime;
    BootServices *boot;
    size_t count;
    struct Config { Guid guid; void *data; } *tables;
} SystemTable;

_Static_assert(offsetof(SystemTable, tables) == 112, "EFI_CONFIGURATION_TABLE");
_Static_assert(offsetof(SystemTable, boot) == 96, "EFI_SYSTEM_TABLE");
_Static_assert(offsetof(BootServices, handle_protocol) == 152, "EFI_HANDLE_PROTOCOL");
_Static_assert(offsetof(BootServices, exit_boot_services) == 232, "EFI_BOOT_SERVICES");
_Static_assert(offsetof(BootServices, stall) == 248, "EFI_STALL");

extern const struct {
    const uint8_t *bytes;
    size_t size;
} kernel;

// A firmware boot manager may clear the display immediately on return.
static Status unsupported(SystemTable *system, const uint16_t *message) {
    if (system->console) {
        system->console->print(system->console, message);
        system->boot->stall(3000000);
    }
    return 0x8000000000000003ULL; // EFI_UNSUPPORTED
}

// AllocateAddress, EfiLoaderData. Validate the address before any writes.
static int reserve(BootServices *bs, uint64_t address, size_t count) {
    uint64_t actual = address;
    if (bs->allocate(2, 2, count, &actual) != 0) return 0;
    if (actual == address) return 1;
    bs->release(actual, count);
    return 0;
}

#ifdef FULL_BASE
_Static_assert(BASE_BYTES >= 24 && BASE_BYTES < (1 << 30), "invalid base image size");

typedef struct {
    uint32_t revision;
    void *parent, *system, *device;
} LoadedImage;
typedef struct File {
    uint64_t revision;
    Status (*open)(struct File *, struct File **, const uint16_t *, uint64_t, uint64_t);
    Status (*close)(struct File *);
    void *remove;
    Status (*read)(struct File *, size_t *, void *);
} File;
typedef struct FileSystem {
    uint64_t revision;
    Status (*open_volume)(struct FileSystem *, File **);
} FileSystem;
_Static_assert(offsetof(LoadedImage, device) == 24, "EFI_LOADED_IMAGE_PROTOCOL");
_Static_assert(offsetof(File, read) == 32, "EFI_FILE_PROTOCOL");

static const uint16_t *load_base(void *image, BootServices *bs, uint8_t *data, uint32_t machine) {
    static const Guid loaded_id = {0x5b1b31a1, 0x9562, 0x11d2, {0x8e,0x3f,0,0xa0,0xc9,0x69,0x72,0x3b}};
    static const Guid fs_id = {0x964e5b22, 0x6459, 0x11d2, {0x8e,0x39,0,0xa0,0xc9,0x69,0x72,0x3b}};
    void *interface;
    if (bs->handle_protocol(image, &loaded_id, &interface) || !interface)
        return L"SwiftBSD: cannot find EFI boot device.\r\n";
    LoadedImage *loaded = interface;
    if (bs->handle_protocol(loaded->device, &fs_id, &interface) || !interface)
        return L"SwiftBSD: boot device needs EFI Simple File System.\r\n";
    FileSystem *fs = interface;
    File *dir, *file;
    if (fs->open_volume(fs, &dir) || !dir)
        return L"SwiftBSD: cannot open EFI boot volume.\r\n";
    Status status = dir->open(dir, &file, L"\\BASE.IMG", 1, 0); // EFI_FILE_MODE_READ
    dir->close(dir);
    if (status || !file)
        return L"SwiftBSD: missing BASE.IMG on EFI boot volume.\r\n";

    // Trust the build-time length only. Each transfer fits in the reserved
    // GiB. Check the prefix immediately, then require EOF at the exact size.
    const uint16_t *error = L"SwiftBSD: unreadable or wrong-sized BASE.IMG.\r\n";
    for (size_t offset = 0; offset < BASE_BYTES;) {
        size_t size = BASE_BYTES - offset;
        if (size > (1 << 20)) size = 1 << 20;
        size_t got = size;
        if (file->read(file, &got, data + offset) || got != size) goto done;
        if (offset == 0) {
            const uint32_t *header = (const uint32_t *)data;
            if (header[0] != 0x31464253 || header[1] != machine || header[2] != BASE_BYTES) {
                error = L"SwiftBSD: need the matching SBF1 BASE.IMG.\r\n";
                goto done;
            }
        }
        offset += size;
    }
    size_t got = 1;
    uint8_t extra;
    if (!file->read(file, &got, &extra) && got == 0) error = NULL;
done:
    file->close(file);
    return error;
}
#endif
