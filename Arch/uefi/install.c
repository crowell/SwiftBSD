// UEFI-only ISO installer. The build supplies an immutable table of complete
// disk layouts and per-MiB CRCs. No offsets or lengths come from the CD.
#include "efi.h"

enum {
    MiB = 1 << 20, sectors_per_gib = 1 << 21,
    chunks = sizeof(checksums) / sizeof(checksums[0]),
    pages = (chunks + 1) * (MiB / 4096)
};
_Static_assert(chunks <= 1024 && chunks >= 80, "bad payload");
_Static_assert(sizeof(tables) / sizeof(tables[0]) == 61, "missing GPT");
_Static_assert(sizeof(seed) == 5 * 512, "unexpected data format");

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

static SystemTable *st;
static BootServices *bs;

static void print(const uint16_t *message) {
    st->console->print(st->console, message);
}

static void color(unsigned attribute) {
    st->console->color(st->console, attribute);
}

static void number(unsigned value) {
    uint16_t text[12];
    int i = 11;
    text[i] = 0;
    do {
        text[--i] = '0' + value % 10;
        value /= 10;
    } while (value);
    print(text + i);
}

static int key(void) {
    Key k;
    size_t index;
    Keyboard *in = st->input;
    for (;;) {
        if (bs->wait(1, &in->event, &index)) return -1;
        Status status = in->read(in, &k);
        if (status == 0x8000000000000006ULL) continue; // EFI_NOT_READY
        if (status) return -1;
        if (k.scan == 23) return 27; // Esc
        if (k.character) return k.character;
    }
}

static int confirm(void) {
    const uint16_t word[] = L"INSTALL";
    color(15);
    print(L"  Type INSTALL and press Enter to continue. Esc cancels.\r\n  > ");
    unsigned i = 0;
    for (;;) {
        int ch = key();
        if (ch < 0) return 0;
        if (ch == '\r' || ch == '\n') return i == 7;
        if (ch == 8 || ch == 127) {
            if (i) { --i; print(L"\b \b"); }
            continue;
        }
        if (ch >= 'a' && ch <= 'z') ch -= 32;
        if (i == 7 || word[i] != ch) return 0;
        uint16_t echo[2] = {word[i++], 0};
        print(echo);
    }
}

// Refuse physical disks. Only the same legacy VirtIO controllers that the
// Swift kernel will use after ExitBootServices are eligible.
static int controller(void *handle) {
    void *p;
#if defined(__aarch64__)
    static const Guid path = {0x09576e91,0x6d3f,0x11d2,{0x8e,0x39,0,0xa0,0xc9,0x69,0x72,0x3b}};
    if (bs->handle_protocol(handle, &path, &p) || !p) return 0;
    const uint8_t *node = p;
    // EDK2's virtio-mmio VenHw node contains an LE64 register address.
    const uint8_t prefix[] = {1,4,28,0, 0x9e,0xca,0x7d,0x83,0x74,0xe8,0x82,0x4d,
                              0xb2,0x9a,0x23,0xfe,0x0e,0x23,0xd1,0xe2};
    for (unsigned i = 0; i < sizeof(prefix); i++) if (node[i] != prefix[i]) return 0;
    uint64_t address;
    bs->copy(&address, node + 20, 8);
    return address >= 0x0a000000 && address < 0x0a004000 && !(address % 512) &&
           node[28] == 0x7f && node[29] == 0xff;
#else
    static const Guid pci = {0x4cf5b200,0x68b8,0x4ca5,{0x9e,0xec,0xb2,0x3e,0x3f,0x50,2,0x9a}};
    typedef struct PCI {
        void *unused[6];
        Status (*read)(struct PCI *, unsigned, unsigned, size_t, void *);
        void *unused2[7];
        Status (*location)(struct PCI *, size_t *, size_t *, size_t *, size_t *);
    } PCI;
    if (bs->handle_protocol(handle, &pci, &p) || !p) return 0;
    PCI *device = p;
    size_t segment, bus, slot, fn;
    uint32_t id;
    return !device->location(device, &segment, &bus, &slot, &fn) &&
           !segment && !bus && slot == 5 && !fn &&
           !device->read(device, 2, 0, 1, &id) && id == 0x10011af4;
#endif
}

static int zero(const uint64_t *p) {
    uint64_t bits = 0;
    for (unsigned i = 0; i < MiB / 8; i++) bits |= p[i];
    return bits == 0;
}

static int store(Block *disk, uint32_t id, uint64_t sector, size_t size,
                 uint8_t *data, uint8_t *scratch) {
    if (disk->write(disk, id, sector, size, data) ||
        disk->read(disk, id, sector, size, scratch)) return 0;
    const uint64_t *a = (const uint64_t *)data, *b = (const uint64_t *)scratch;
    for (size_t i = 0; i < size / 8; i++) if (a[i] != b[i]) return 0;
    return 1;
}

static const uint16_t *install(Block *cd, Block *disk, uint8_t *image) {
    uint32_t disc_id = cd->media->id, id = disk->media->id;
    uint64_t sectors = disk->media->last + 1;
    if (!sectors || sectors % sectors_per_gib ||
        sectors < 5ULL * sectors_per_gib || sectors > 65ULL * sectors_per_gib)
        return L"Use a new disk of 5 to 65 whole GiB. Recommended size is 32 GiB.";
    unsigned gib = (unsigned)(sectors / sectors_per_gib);
    print(L"  Target       "); number(gib); print(L" GiB VirtIO disk\r\n");
    print(L"  System       Swift kernel, FreeBSD userland and Xfce\r\n");
    print(L"  Storage      "); number(gib - 1); print(L" GiB for data and snapshots\r\n\r\n");
    uint8_t *scratch = image + (size_t)chunks * MiB;
    if (disk->read(disk, id, 0, MiB, scratch))
        return L"Cannot read target. No changes made.";
    if (!zero((const uint64_t *)scratch))
        return L"Disk is not blank. No changes made.\r\n  If already installed, eject the ISO before restarting.";
    print(L"  Setup creates two partitions on a completely blank disk.\r\n");
    print(L"  This preview starts a desktop session as root.\r\n\r\n");
    if (!confirm()) return L"Cancelled. No changes made.";
    color(7);
    print(L"\r\n\r\n  Checking every sector of the target ");
    for (unsigned i = 0; i < gib * 1024; i++) {
        if (disk->read(disk, id, i * 2048, MiB, scratch))
            return L"Cannot read target. No changes made.";
        if (!zero((const uint64_t *)scratch))
            return L"Disk is not blank. No changes made.";
        if (i % 2048 == 0) print(L".");
    }

    print(L"\r\n  Reading and checking the installation disc ");
    for (unsigned i = 0; i < chunks; i++) {
        uint32_t crc;
        uint8_t *part = image + i * MiB;
        if (cd->read(cd, disc_id, cd_lba + i * 512, MiB, part) ||
            bs->crc32(part, MiB, &crc) || crc != checksums[i])
            return L"Disc read or checksum failed. No changes made.";
        if (i % 64 == 0) print(L".");
    }

    // Skip both old GPTs. The first and last MiB are outside the ESP.
    // Retain the original media ID on every transfer, including readback.
    print(L"\r\n  Writing and verifying the system ");
    const uint16_t *failed = L"Disk write or verification failed. Installation incomplete.";
    for (unsigned i = 1; i < chunks - 1; i++) {
        if (!store(disk, id, i * 2048, MiB, image + i * MiB, scratch)) return failed;
        if (i % 64 == 0) print(L".");
    }
    print(L"\r\n  Creating persistent storage and both partition tables ...");
    bs->copy(image, seed, sizeof(seed));
    uint64_t count = sectors - sectors_per_gib;
    bs->copy(image + 16, &count, sizeof(count));
    if (!store(disk, id, data_lba, sizeof(seed), image, scratch) || disk->flush(disk))
        return failed;

    // Publish the primary boot record last. Arrays have two populated entries.
    unsigned index = gib - 5;
    bs->fill(image, 33 * 512, 0);
    bs->copy(image, tables[index].primary + 1024, 256);
    bs->copy(image + 32 * 512, tables[index].backup, 92);
    if (!store(disk, id, sectors - 33, 33 * 512, image, scratch) || disk->flush(disk))
        return failed;
    bs->fill(image, 34 * 512, 0);
    bs->copy(image, tables[index].primary, 1280);
    if (!store(disk, id, 0, 34 * 512, image, scratch) || disk->flush(disk)) return failed;
    color(10);
    return L"Installation complete.\r\n  After shutdown, eject the ISO and start the VM to open Xfce.";
}

static const uint16_t *setup(void) {
    static const Guid block = {0x964e5b21,0x6459,0x11d2,{0x8e,0x39,0,0xa0,0xc9,0x69,0x72,0x3b}};
    size_t n;
    void **handles;
    if (bs->locate_handles(2, &block, NULL, &n, &handles))
        return L"No block devices found.";
    Block *disk = NULL, *cd = NULL;
    unsigned targets = 0, sources = 0;
    for (size_t i = 0; i < n; i++) {
        void *p;
        if (bs->handle_protocol(handles[i], &block, &p) || !p) continue;
        Block *device = p;
        const Media *m = device->media;
        if (!m || !m->present || m->partition) continue;
        // EDK2 on virt also exposes the 64 MiB variable flash as Block I/O.
        // Only count whole drives with the kernel's 512-byte sector size.
        if (!m->read_only && m->block == 512) {
            targets++;
            if (!m->removable && m->align <= 4096 && controller(handles[i]))
                disk = device;
        } else if (m->read_only && m->block == 2048 && m->align <= 4096 &&
                   m->last == cd_lba + chunks * 512 - 1) {
            sources++;
            cd = device;
        }
    }
    bs->free_pool(handles);
    if (sources != 1) return L"Attach the SwiftBSD installer as the only installation CD/DVD.";
    if (targets != 1 || !disk)
        return L"Attach exactly one writable VirtIO disk using the SwiftBSD VM profile.";
    uint64_t buffer = 0;
    if (bs->allocate(0, 2, pages, &buffer)) return L"Insufficient memory for the installation image.";
    const uint16_t *message = install(cd, disk, (uint8_t *)buffer);
    bs->release(buffer, pages);
    return message;
}

Status efi_main(void *image, SystemTable *system) {
    (void)image;
    st = system;
    bs = system->boot;
    if (!system->console || !system->input || !system->input->event ||
        bs->watchdog(0, 0, 0, NULL)) return 0x8000000000000003ULL;
    color(7);
    st->console->clear(st->console);
    color(11);
#if defined(__aarch64__)
    print(L"\r\n  SwiftBSD    |    Xfce desktop installer    |    ARM64\r\n");
#else
    print(L"\r\n  SwiftBSD    |    Xfce desktop installer    |    amd64\r\n");
#endif
    print(L"  --------------------------------------------------------\r\n\r\n");
    color(7);
    const uint16_t *result = setup();
    print(L"\r\n\r\n  "); print(result);
    color(15);
    print(L"\r\n\r\n  Press Enter to power off.\r\n");
    int ch;
    do { ch = key(); } while (ch >= 0 && ch != '\r' && ch != '\n');
    st->runtime->reset(2, 0, 0, NULL); // EfiResetShutdown
    return 0;
}
