// Flat, single-writer filesystem for the serial shell. Each of the two
// directories describes a complete generation, including its sector chains.
// Write replacement data to free sectors, then commit the inactive directory.
// Losing power mid-write leaves the active directory and its data untouched.
#include "flash.h"
#include "flashfs.h"
#include "mabi.h"
#include "platform.h"
#ifdef XIAO
#include "ble.h"
#endif
#include <stddef.h>

enum {
    SECTORS = FLASH_BYTES / FLASH_SECTOR, FIRST = 2, END = 0xffff,
    CAPACITY = (SECTORS - FIRST) * FLASH_SECTOR,
    FILES = 64, NAME = 24, MAGIC = 0x314d4253 // "SBM1" on little-endian ARM
};

struct file {
    char name[NAME];
    uint32_t size, checksum;
    uint16_t first, reserved;
};
struct directory {
    uint32_t magic, generation, cursor;
    uint16_t next[SECTORS]; // 0 = unused, END = last sector
    struct file files[FILES];
    uint32_t checksum;
};

_Static_assert(sizeof(struct directory) <= FLASH_SECTOR, "directory does not fit");
static struct directory banks[2];
static uint8_t sector[FLASH_SECTOR] __attribute__((aligned(4)));
static int active;

static uint32_t crc32(uint32_t crc, const void *data, unsigned n) {
    const uint8_t *p = data;
    crc = ~crc;
    while (n--) {
        crc ^= *p++;
        for (unsigned bit = 0; bit < 8; bit++)
            crc = (crc >> 1) ^ (0xedb88320u & (0u - (crc & 1)));
    }
    return ~crc;
}

static uint32_t checksum(const struct directory *d) {
    return crc32(0, d, offsetof(struct directory, checksum));
}

static void clear(void *buf, unsigned n) {
    uint8_t *p = buf;
    while (n--) *p++ = 0;
}

static int same(const char *a, const char *b) {
    while (*a && *a == *b) { a++; b++; }
    return *a == *b;
}

static int valid_name(const char *s) {
    if (!*s || same(s, ".") || same(s, "..")) return 0;
    for (; *s; ++s) {
        char c = *s;
        if (!(('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') ||
              ('0' <= c && c <= '9') || c == '-' || c == '_' || c == '.')) return 0;
    }
    return 1;
}

static int valid(const struct directory *d) {
    if (d->magic != MAGIC || d->cursor < FIRST || d->cursor >= SECTORS ||
        d->checksum != checksum(d)) return 0;
    uint8_t used[SECTORS];
    clear(used, sizeof used);
    for (unsigned i = 0; i < FILES; ++i) {
        const struct file *f = &d->files[i];
        if (!f->name[0]) continue;
        if (f->size > CAPACITY || f->name[NAME - 1] || !valid_name(f->name)) return 0;
        for (unsigned j = 0; j < i; ++j)
            if (same(d->files[j].name, f->name)) return 0;
        unsigned block = f->first;
        for (unsigned n = 0; n < f->size; n += FLASH_SECTOR) {
            if (block < FIRST || block >= SECTORS || used[block]) return 0;
            used[block] = 1;
            block = d->next[block];
        }
        if (block != END) return 0;
    }
    for (unsigned i = FIRST; i < SECTORS; ++i)
        if (used[i] != (d->next[i] != 0)) return 0;
    return 1;
}

// Never fall back to a stale generation on an I/O failure. An invalid CRC
// on a successfully read bank, on the other hand, can mean a torn commit.
static int mount_volume(void) {
    if (!flash_init()) return 0;
    active = -1;
    for (int i = 0; i < 2; ++i) {
        struct directory *d = &banks[i];
        if (!flash_read(i * FLASH_SECTOR, d, sizeof *d)) return 0;
        if (valid(d) && (active < 0 || (int32_t)(d->generation - banks[active].generation) > 0))
            active = i;
    }
    return 1;
}

// Keep long reads and copy-on-write transfers responsive without consuming
// shell input or dispatching another filesystem operation from this one.
static void service_links(void) {
#ifdef XIAO
    usb_service();
    ble_service();
#endif
}

static int program_sector(unsigned block, const void *data, unsigned n) {
    const uint8_t *src = data;
    uint8_t verify[FLASH_PAGE] __attribute__((aligned(4)));
    unsigned address = block * FLASH_SECTOR;
    if (!flash_erase(address)) return 0;
    while (n) {
        unsigned count = n < FLASH_PAGE ? n : FLASH_PAGE;
        if (!flash_program(address, src, count) || !flash_read(address, verify, count)) return 0;
        for (unsigned i = 0; i < count; ++i)
            if (src[i] != verify[i]) return 0;
        address += count;
        src += count;
        n -= count;
    }
    service_links();
    return 1;
}

static int commit(struct directory *d) {
    d->generation++;
    d->checksum = checksum(d);
    return program_sector(active == 0 ? 1 : 0, d, sizeof *d);
}

static void release(struct directory *d, unsigned block) {
    while (block != END) {
        unsigned next = d->next[block];
        d->next[block] = 0;
        block = next;
    }
}

static unsigned allocate(struct directory *d) {
    for (unsigned i = FIRST; i < SECTORS; ++i) {
        unsigned block = d->cursor;
        if (++d->cursor == SECTORS) d->cursor = FIRST;
        if (!d->next[block]) {
            d->next[block] = END;
            return block;
        }
    }
    return END;
}

static const char io_error[] = "fs: I/O error\n";

// Appending preserves the full sectors and replaces only the partial tail.
// Keep replaced sectors allocated until every new sector is on the chip.
static int store(struct directory *d, struct file *f,
                 const uint8_t *data, unsigned n, int append) {
    if (n > CAPACITY - (append ? f->size : 0)) return -M_EFBIG;
    if (append && !n) return 0;
    uint16_t *link = &f->first;
    unsigned fill = 0;
    if (append) {
        fill = f->size % FLASH_SECTOR;
        for (unsigned i = 0; i < f->size / FLASH_SECTOR; ++i)
            link = &d->next[*link];
        if (fill && !flash_read(*link * FLASH_SECTOR, sector, fill)) return -M_EIO;
    } else {
        f->size = f->checksum = 0;
    }
    unsigned replaced = *link;
    *link = END;
    f->size += n;
    f->checksum = crc32(f->checksum, data, n);
    while (n) {
        unsigned block = allocate(d);
        if (block == END) return -M_ENOSPC;
        *link = block;
        link = &d->next[block];
        while (n && fill < FLASH_SECTOR) {
            sector[fill++] = *data++;
            --n;
        }
        if (!program_sector(block, sector, fill)) return -M_EIO;
        fill = 0;
    }
    release(d, replaced);
    return commit(d) ? 0 : -M_EIO;
}

static void put(const char *s) {
    while (*s) uart_write(*s++);
}

static void number(unsigned n) {
    if (n >= 10) number(n / 10);
    uart_write('0' + n % 10);
}

// Read sectors once, streaming to the CLI when dest is NULL. The checksum
// covers the entire object, including bytes outside the requested range.
static int read_file(const struct directory *d, const struct file *f, unsigned offset,
                     uint8_t *dest, unsigned capacity) {
    uint32_t crc = 0;
    unsigned remaining = f->size, copied = 0;
    for (unsigned block = f->first; block != END; block = d->next[block]) {
        unsigned count = remaining < FLASH_SECTOR ? remaining : FLASH_SECTOR;
        if (!flash_read(block * FLASH_SECTOR, sector, count)) {
            if (!dest) put(io_error);
            return -M_EIO;
        }
        crc = crc32(crc, sector, count);
        if (!dest) {
            for (unsigned i = 0; i < count; ++i)
                uart_write(sector[i] >= 32 && sector[i] <= 126 ? sector[i] : '?');
        } else if (offset >= count) {
            offset -= count;
        } else {
            for (unsigned i = offset; i < count && copied < capacity; ++i)
                dest[copied++] = sector[i];
            offset = 0;
        }
        remaining -= count;
        service_links();
    }
    if (!dest) put("\n");
    if (crc != f->checksum) {
        if (!dest) put("fs: data checksum mismatch\n");
        return -M_EIO;
    }
    return (int)copied;
}

static void list(const struct directory *d, int stats) {
    unsigned files = 0, used = 0, free = 0;
    for (unsigned i = 0; i < FILES; ++i) {
        const struct file *f = &d->files[i];
        if (!f->name[0]) continue;
        ++files;
        used += f->size;
        if (!stats) {
            put(f->name); put(" "); number(f->size); put("\n");
        }
    }
    if (stats) {
        for (unsigned i = FIRST; i < SECTORS; ++i)
            if (!d->next[i]) ++free;
        number(used); put(" bytes, "); number(free); put("/"); number(SECTORS - FIRST);
        put(" sectors free, "); number(files); put("/"); number(FILES); put(" files\n");
    } else if (!files) put("(empty)\n");
}

// A new directory entry becomes visible only when store() commits its data.
static int lookup(struct directory *d, const char *name, int create, struct file **result) {
    struct file *empty = NULL;
    for (unsigned i = 0; i < FILES; ++i) {
        struct file *f = &d->files[i];
        if (same(f->name, name)) {
            *result = f;
            return 0;
        }
        if (!f->name[0]) empty = f;
    }
    if (!create) return -M_ENOENT;
    if (!empty) return -M_ENOSPC;
    clear(empty, sizeof *empty);
    for (unsigned i = 0; name[i]; ++i) empty->name[i] = name[i];
    empty->first = END;
    *result = empty;
    return 1;
}

static int remove_file(struct directory *d, struct file *f) {
    release(d, f->first);
    clear(f, sizeof *f);
    return commit(d) ? 0 : -M_EIO;
}

static int mount_files(void) {
    if (!mount_volume()) return -M_EIO;
    return active < 0 ? -M_ENODEV : 0;
}

static int get_file(const char *name, int create, struct file **result) {
    if (!name) return -M_EINVAL;
    unsigned len = 0;
    while (len < NAME && name[len]) ++len;
    if (len == NAME) return -M_ENAMETOOLONG;
    if (!valid_name(name)) return -M_EINVAL;
    int err = mount_files();
    return err ? err : lookup(&banks[active], name, create, result);
}

int fs_size(const char *name) {
    struct file *f;
    int result = get_file(name, 0, &f);
    return result < 0 ? result : (int)f->size;
}

int fs_read(const char *name, unsigned offset, unsigned char *dest, unsigned capacity) {
    if (!dest && capacity) return -M_EFAULT;
    struct file *f;
    int result = get_file(name, 0, &f);
    if (result < 0) return result;
    if (!capacity || offset >= f->size) return 0;
    return read_file(&banks[active], f, offset, dest, capacity);
}

int fs_write(const char *name, const unsigned char *data, unsigned size, int append) {
    if (!data && size) return -M_EFAULT;
    struct file *f;
    int created = get_file(name, 1, &f);
    if (created < 0) return created;
    int err = store(&banks[active], f, data, size, append && !created);
    return err ? err : (int)size;
}

int fs_remove(const char *name) {
    struct file *f;
    int result = get_file(name, 0, &f);
    return result < 0 ? result : remove_file(&banks[active], f);
}

int fs_dir(unsigned index, char *name) {
    if (!name) return -M_EFAULT;
    int err = mount_files();
    if (err) return err;
    for (unsigned i = 0; i < FILES; ++i) {
        const char *s = banks[active].files[i].name;
        if (!*s) continue;
        if (index) { --index; continue; }
        // valid() checked the terminator and length during the mount.
        do *name++ = *s; while (*s++);
        return 1;
    }
    return 0;
}

int fs_list(void) {
    int err = mount_files();
    if (err) return err;
    list(&banks[active], 0);
    return 0;
}

static void file_command(struct directory *d, const char *cmd, const char *args) {
    char name[NAME];
    unsigned len = 0;
    while (*args && *args != ' ' && len < NAME - 1) name[len++] = *args++;
    name[len] = 0;
    int writing = same(cmd, "write") || same(cmd, "append");
    if (!valid_name(name) || (*args && (*args != ' ' || !writing))) {
        put("fs: expected a 1-23 byte filename (letters, digits, '.', '_' or '-')\n");
        return;
    }
    while (*args == ' ') ++args;
    struct file *f;
    int created = lookup(d, name, writing, &f);
    if (created < 0) {
        put(created == -M_ENOENT ? "fs: not found\n" : "fs: directory full\n");
    } else if (writing) {
        unsigned n = 0;
        while (args[n]) ++n;
        int error = store(d, f, (const uint8_t *)args, n, !created && same(cmd, "append"));
        if (error) { put(error == -M_EIO ? io_error : "fs: no free sectors\n"); return; }
        put(name); put(": "); number(f->size); put(" bytes\n");
    } else if (same(cmd, "cat")) {
        read_file(d, f, 0, NULL, 0);
    } else {
        put(remove_file(d, f) ? io_error : "removed\n");
    }
}

int fs_command(const char *cmd, const char *args) {
    if (same(cmd, "fs") && same(args, "id")) {
        (void)flash_init();
        unsigned id = flash_id();
        if (!id) put("flash: no JEDEC ID\n");
        else {
            put("flash: JEDEC ");
            for (int shift = 20; shift >= 0; shift -= 4)
                uart_write("0123456789abcdef"[(id >> shift) & 15]);
            put("\n");
        }
        return 1;
    }
    int fs = same(cmd, "fs"), ls = same(cmd, "ls"), df = same(cmd, "df");
    if (!(fs || ls || df || same(cmd, "write") || same(cmd, "append") ||
          same(cmd, "rm") || same(cmd, "cat"))) return 0;
    int format = fs && same(args, "format CONFIRM");
    if (fs && *args && !format && !same(args, "status")) {
        put("usage: fs status | fs format CONFIRM (discards external flash contents)\n");
    } else if ((ls || df) && *args) {
        put("fs: unexpected arguments\n");
    } else if (!mount_volume()) {
        put(io_error);
    } else if (format) {
        struct directory *d = &banks[0];
        unsigned generation = active < 0 ? 0 : banks[active].generation;
        clear(d, sizeof *d);
        d->magic = MAGIC;
        d->generation = generation;
        d->cursor = FIRST;
        put(commit(d) ? "fs: formatted\n" : io_error);
    } else if (active < 0) {
        put("fs: unformatted or corrupt (fs format CONFIRM)\n");
    } else if (fs) {
        put("fs: mounted\n");
    } else if (ls || df) {
        list(&banks[active], df);
    } else {
        file_command(&banks[active], cmd, args);
    }
    return 1;
}
