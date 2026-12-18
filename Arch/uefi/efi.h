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
    void *mode_ops[3];
    Status (*color)(struct Console *, size_t);
    Status (*clear)(struct Console *);
} Console;
_Static_assert(offsetof(Console, clear) == 48, "EFI_CLEAR_SCREEN");
typedef struct {
    uint16_t scan, character;
} Key;
typedef struct Keyboard {
    Status (*reset)(struct Keyboard *, uint8_t);
    Status (*read)(struct Keyboard *, Key *);
    void *event;
} Keyboard;
typedef struct {
    uint64_t header_and_tpl[5];
    Status (*allocate)(unsigned, unsigned, size_t, uint64_t *);
    Status (*release)(uint64_t, size_t);
    Status (*memory_map)(size_t *, void *, size_t *, size_t *, uint32_t *);
    void *allocate_pool;
    Status (*free_pool)(void *);
    void *event_ops[2];
    Status (*wait)(size_t, void **, size_t *);
    void *unused[6];
    Status (*handle_protocol)(void *, const Guid *, void **);
    void *unused2[3];
    Status (*locate_path)(const Guid *, void **, void **);
    void *unused3[5];
    Status (*exit_boot_services)(void *, size_t);
    void *get_next_monotonic_count;
    Status (*stall)(size_t);
    Status (*watchdog)(size_t, uint64_t, size_t, const uint16_t *);
    void *protocol_ops[6];
    Status (*locate_handles)(unsigned, const Guid *, void *, size_t *, void ***);
    void *protocol_ops2[3];
    Status (*crc32)(const void *, size_t, uint32_t *);
    void (*copy)(void *, const void *, size_t);
    void (*fill)(void *, size_t, uint8_t);
} BootServices;
typedef struct {
    uint64_t unused[13];
    void (*reset)(unsigned, Status, size_t, void *);
} Runtime;
typedef struct {
    uint64_t unused[6];
    Keyboard *input;
    void *output_handle;
    Console *console;
    void *error_handle, *error_output;
    Runtime *runtime;
    BootServices *boot;
    size_t count;
    struct Config { Guid guid; void *data; } *tables;
} SystemTable;

_Static_assert(offsetof(SystemTable, tables) == 112, "EFI_CONFIGURATION_TABLE");
_Static_assert(offsetof(SystemTable, boot) == 96, "EFI_SYSTEM_TABLE");
_Static_assert(offsetof(BootServices, handle_protocol) == 152, "EFI_HANDLE_PROTOCOL");
_Static_assert(offsetof(BootServices, locate_path) == 184, "EFI_LOCATE_DEVICE_PATH");
_Static_assert(offsetof(BootServices, exit_boot_services) == 232, "EFI_BOOT_SERVICES");
_Static_assert(offsetof(BootServices, stall) == 248, "EFI_STALL");

_Static_assert(offsetof(SystemTable, input) == 48, "EFI_CON_IN");
_Static_assert(offsetof(BootServices, wait) == 96, "EFI_WAIT_FOR_EVENT");
_Static_assert(offsetof(BootServices, locate_handles) == 312, "EFI_LOCATE_HANDLE_BUFFER");
_Static_assert(offsetof(BootServices, crc32) == 344, "EFI_CALCULATE_CRC32");
_Static_assert(offsetof(Runtime, reset) == 104, "EFI_RESET_SYSTEM");

extern const struct {
    const uint8_t *bytes;
    size_t size;
} kernel;

// A firmware boot manager may clear the display immediately on return.
static inline Status unsupported(SystemTable *system, const uint16_t *message) {
    if (system->console) {
        system->console->print(system->console, message);
        system->boot->stall(3000000);
    }
    return 0x8000000000000003ULL; // EFI_UNSUPPORTED
}

// AllocateAddress, EfiLoaderData. Validate the address before any writes.
static inline int reserve(BootServices *bs, uint64_t address, size_t count) {
    uint64_t actual = address;
    if (bs->allocate(2, 2, count, &actual) != 0) return 0;
    if (actual == address) return 1;
    bs->release(actual, count);
    return 0;
}

typedef struct {
    uint32_t id;
    uint8_t removable, present, partition, read_only, cached;
    uint32_t block, align;
    uint64_t last;
} Media;
typedef struct Block {
    uint64_t revision;
    Media *media;
    void *reset;
    Status (*read)(struct Block *, uint32_t, uint64_t, size_t, void *);
    Status (*write)(struct Block *, uint32_t, uint64_t, size_t, void *);
    Status (*flush)(struct Block *);
} Block;
_Static_assert(offsetof(Media, last) == 24, "EFI_BLOCK_IO_MEDIA");

typedef struct {
    uint32_t revision;
    void *parent, *system, *device;
} LoadedImage;

// The native file reader runs before ExitBootServices. Its two MiB
// executable segment must not land in firmware's non-executable data.
// Reserve the remainder (including file slots and stack) as loader data.
static inline int reserve_kernel(BootServices *bs, uint64_t base, size_t pages) {
#ifdef NATIVE_ROOT
#ifdef __aarch64__
    const size_t code = 1024; // two MiB FDT followed by two MiB text
#else
    const size_t code = 512;
#endif
    uint64_t actual = base;
    if (pages <= code || bs->allocate(2, 1, code, &actual)) return 0;
    if (actual == base && reserve(bs, base + (code << 12), pages - code)) return 1;
    bs->release(actual, code);
    return 0;
#else
    return reserve(bs, base, pages);
#endif
}

static inline void release_kernel(BootServices *bs, uint64_t base, size_t pages) {
#ifdef NATIVE_ROOT
#ifdef __aarch64__
    const size_t code = 1024;
#else
    const size_t code = 512;
#endif
    bs->release(base + (code << 12), pages - code);
    pages = code;
#endif
    bs->release(base, pages);
}

#if defined(FULL_BASE) && !defined(NATIVE_ROOT)
_Static_assert(BASE_BYTES >= 24 && BASE_BYTES < (1 << 30), "invalid base image size");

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
