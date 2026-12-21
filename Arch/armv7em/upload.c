// Stop-and-wait transfer over the ASCII shell. Only a complete checked image
// reaches the filesystem, and installation never starts a process.
#include "upload.h"
#include "mabi.h"
#include "platform.h"
#include "vfs.h"

static char path[M_PATH_MAX + 1];
static unsigned total, received, checksum, expected;

int upload_active(void) { return total != 0; }
void upload_cancel(void) { total = 0; }

static void put(const char *s) {
    while (*s) uart_write(*s++);
}

static void number(unsigned n) {
    if (n >= 10) number(n / 10);
    uart_write('0' + n % 10);
}

static int prefix(const char *s, const char *word) {
    while (*word) if (*s++ != *word++) return 0;
    return 1;
}

static int equal(const char *s, const char *word) {
    while (*s && *s == *word) { ++s; ++word; }
    return *s == *word;
}

static int hex(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

// Counts and offsets both fit within the staging buffer.
static int decimal(const char **p, unsigned *n) {
    if (**p < '0' || **p > '9') return 0;
    *n = 0;
    while (**p >= '0' && **p <= '9') {
        *n = *n * 10 + (**p - '0');
        ++*p;
        if (*n > UPLOAD_LIMIT) return 0;
    }
    if (**p != ' ') return 0;
    ++*p;
    return 1;
}

static const char *begin(const char *s) {
    unsigned n = 0, size;
    while (*s && *s != ' ' && n < M_PATH_MAX) path[n++] = *s++;
    path[n] = 0;
    if (!vfs_installable(path) || *s != ' ') return "invalid path";
    ++s;
    if (!decimal(&s, &size) || !size) return "invalid size";
    expected = 0;
    for (unsigned i = 0; i < 8; ++i) {
        int digit = hex(*s++);
        if (digit < 0) return "invalid CRC";
        expected = expected * 16 + digit;
    }
    if (*s) return "invalid CRC";
    received = 0;
    checksum = ~0u;
    total = size;
    return 0;
}

static const char *data(const char *s) {
    unsigned offset;
    if (!decimal(&s, &offset) || offset != received) return "invalid offset";
    if (!*s) return "invalid hex";
    while (*s) {
        int hi = hex(*s++);
        int lo = hex(*s++);
        if (hi < 0 || lo < 0) return "invalid hex";
        if (received >= total) return "length mismatch";
        unsigned byte = (unsigned)(hi * 16 + lo);
        image_buffer[received++] = byte;
        checksum ^= byte;
        for (unsigned bit = 0; bit < 8; ++bit)
            checksum = (checksum >> 1) ^ (0xedb88320u & (0u - (checksum & 1)));
    }
    return 0;
}

int upload_command(const char *cmd, const char *args) {
    if (!equal(cmd, "upload")) return 0;
    put("upload: ");
    const char *error = 0;
    if (equal(args, "abort")) {
        upload_cancel();
        put("aborted");
    } else if (prefix(args, "begin ")) {
        error = begin(args + 6);
        if (!error) put("ready");
    } else if (!upload_active()) error = "no transfer";
    else if (prefix(args, "data ")) {
        error = data(args + 5);
        if (!error) number(received);
    } else if (equal(args, "end")) {
        if (received != total) error = "length mismatch";
        else if (~checksum != expected) error = "CRC mismatch";
        else {
            int result = vfs_install(path, image_buffer, total);
            if (result < 0) {
                put("install error ");
                number(0u - (unsigned)result);
            } else put("installed");
        }
        upload_cancel();
    } else error = "invalid command";
    if (error) {
        upload_cancel();
        put(error);
    }
    uart_write('\n');
    return 1;
}
