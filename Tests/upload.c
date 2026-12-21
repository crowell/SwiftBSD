// Exercise transfer state and corruption handling without a flash chip.
#include "upload.h"
#include "vfs.h"
#include "mabi.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

_Alignas(8) unsigned char image_buffer[UPLOAD_LIMIT] = {0};
static char output[96];
static unsigned used, calls;

void uart_write(unsigned char c) {
    assert(used + 1 < sizeof output);
    output[used++] = c;
    output[used] = 0;
}

int vfs_installable(const char *path) {
    return !strcmp(path, "/bin/app") || !strcmp(path, "/flash/app") || !strcmp(path, "/bin/n");
}

int vfs_install(const char *path, const unsigned char *bytes, unsigned size) {
    ++calls;
    if (!strcmp(path, "/flash/app")) {
        assert(size == 3 && !memcmp(bytes, "\0\xff\0", 3));
        return -M_ENOSPC;
    }
    assert(!strcmp(path, "/bin/app"));
    if (size == 9) assert(!memcmp(bytes, "123456789", 9));
    else {
        assert(size == UPLOAD_LIMIT);
        for (unsigned i = 0; i < size; ++i) assert(bytes[i] == (i & 255));
    }
    return 0;
}

static void check(const char *args, const char *reply, int active) {
    used = 0;
    assert(upload_command("upload", args));
    assert(!strncmp(output, "upload: ", 8) && !strcmp(output + 8, reply));
    assert(upload_active() == active);
}

int main(void) {
    assert(!upload_command("uploadx", "") && !upload_active());
    check("end", "no transfer\n", 0);
    check("begin /bin/../file 1 d202ef8d", "invalid path\n", 0);
    check("begin /flash/.. 1 d202ef8d", "invalid path\n", 0);
    check("begin /tmp/n 1 d202ef8d", "invalid path\n", 0);
    check("begin /bin/n 0 d202ef8d", "invalid size\n", 0);
    check("begin /bin/n 24577 d202ef8d", "invalid size\n", 0);
    check("begin /bin/n 4294967297 d202ef8d", "invalid size\n", 0);
    check("begin /bin/n 1 d202ef8", "invalid CRC\n", 0);
    check("begin /bin/n 1 d202ef8d extra", "invalid CRC\n", 0);
    const char *begin = "begin /bin/app 9 cbf43926";
    check(begin, "ready\n", 1);
    check("data 0 31", "1\n", 1);
    check("data 0 31", "invalid offset\n", 0);
    check("data 1 32", "no transfer\n", 0);
    check(begin, "ready\n", 1);
    check("data 0 312", "invalid hex\n", 0);
    check(begin, "ready\n", 1);
    check("data 0 g3", "invalid hex\n", 0);
    check(begin, "ready\n", 1);
    check("data 0 31", "1\n", 1);
    check("end", "length mismatch\n", 0);
    check(begin, "ready\n", 1);
    check("abort", "aborted\n", 0);
    check("begin /bin/n 1 d202ef8d", "ready\n", 1);
    check("data 0 0001", "length mismatch\n", 0);
    check("begin /bin/n 1 d202ef8d", "ready\n", 1);
    check("data 0 01", "1\n", 1);
    check("end", "CRC mismatch\n", 0);
    assert(calls == 0);
    check(begin, "ready\n", 1);
    check("data 0 31323334", "4\n", 1);
    check("data 4 3536373839", "9\n", 1);
    check("end", "installed\n", 0);
    check("end", "no transfer\n", 0);
    check("begin /flash/app 3 6c652460", "ready\n", 1);
    check("data 0 00FF00", "3\n", 1);
    check("end", "install error 28\n", 0);
    assert(calls == 2);

    check("begin /bin/app 24576 900fceee", "ready\n", 1);
    for (unsigned pos = 0; pos < UPLOAD_LIMIT;) {
        char args[97], reply[16];
        int offset = snprintf(args, sizeof args, "data %u ", pos);
        for (unsigned i = 0; i < 39 && pos < UPLOAD_LIMIT; ++i)
            offset += snprintf(args + offset, sizeof args - offset, "%02x", pos++ & 255);
        assert(offset + 7 <= 96);
        snprintf(reply, sizeof reply, "%u\n", pos);
        check(args, reply, 1);
    }
    check("end", "installed\n", 0);
    assert(calls == 3);
    puts("SwiftBSD-M uploads passed CRC, cancellation, offsets, binary data and 24 KiB boundary");
}
