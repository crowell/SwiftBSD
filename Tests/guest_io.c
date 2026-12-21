// Host-side 2.11BSD syscall tests. Use the native VFS, a flat 64 KiB test
// address space and two tiny ROM files. No downloaded binaries needed.
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "guest.h"
#include "platform.h"
#include "sensors.h"
#include "flashfs.h"

static struct session session;
struct session *bsd = &session;
struct process *cur = session.proc;
static byte mem[65536];
static unsigned samples;
const struct pdp_image pdp_images[] = {
    {"ls", (const byte *)"abcd", 4}, {"cat", (const byte *)"ef", 2}, {0}
};

int guest_equal(const char *s, const char *t) { return !strcmp(s, t); }
const struct pdp_image *guest_find(const char *path) {
    if (strncmp(path, "/bin/", 5)) return NULL;
    for (const struct pdp_image *i = pdp_images; i->name; ++i)
        if (!strcmp(path+5, i->name)) return i;
    return NULL;
}
int guest_copyin(unsigned addr, void *dst, unsigned n) {
    if (addr > sizeof mem || n > sizeof mem - addr) return -M_EFAULT;
    memcpy(dst, mem + addr, n);
    return 0;
}
int guest_copyout(unsigned addr, const void *src, unsigned n) {
    if (addr > sizeof mem || n > sizeof mem - addr) return -M_EFAULT;
    memcpy(mem + addr, src, n);
    return 0;
}
unsigned pdp_load(unsigned addr, unsigned kind) {
    assert(kind <= 1 && addr + kind < sizeof mem);
    return mem[addr] | (kind ? mem[addr+1] << 8 : 0);
}
void pdp_store(unsigned addr, unsigned value, unsigned kind) {
    assert(kind <= 1 && addr + kind < sizeof mem);
    mem[addr] = (byte)value;
    if (kind) mem[addr+1] = (byte)(value >> 8);
}
int guest_string(char *buf, unsigned max, unsigned addr) {
    for (unsigned i = 0; i < max; ++i) {
        if (addr+i >= sizeof mem) return -M_EFAULT;
        if (!(buf[i] = (char)mem[addr+i])) return 0;
    }
    return -M_ENAMETOOLONG;
}

int sensor_line(enum sensor node, char *text, unsigned capacity) {
    assert(node == SENSOR_IMU && capacity >= 3);
    strcpy(text, "1\n");
    ++samples;
    return 0;
}
unsigned milliseconds(void) { return 42; }
unsigned led_mode(int mode) { (void)mode; return 0; }
TaskInfo task_info(unsigned slot) { (void)slot; return (TaskInfo){0}; }
void uart_write(unsigned char c) { (void)c; }
int fs_size(const char *name) { (void)name; return -M_ENODEV; }
int fs_read(const char *name, unsigned pos, byte *p, unsigned n) {
    (void)pos; (void)p; (void)n; return fs_size(name);
}
int fs_write(const char *name, const byte *p, unsigned n, int append) {
    (void)p; (void)n; (void)append; return fs_size(name);
}
int fs_remove(const char *name) { return fs_size(name); }
int fs_dir(unsigned index, char *name) { (void)index; return fs_size(name); }
int fs_list(void) { return -M_ENODEV; }
int fs_command(const char *cmd, const char *args) { (void)cmd; (void)args; return 0; }

enum { READ = 3, WRITE, OPEN, CLOSE, CREAT = 8, UNLINK = 10, CHDIR = 12,
       SEEK = 19, STAT = 38, DUP = 41, PIPE, FSTAT = 62, DUP2 = 90, FCNTL = 92,
       READV = 120, WRITEV };
static int io(unsigned code, unsigned a, unsigned b, unsigned c) {
    return guest_io(code, a, b, c, 0);
}
static unsigned arg(const char *s) {
    assert(!guest_copyout(900, s, (unsigned)strlen(s)+1));
    return 900;
}
static unsigned dircount(const char *path) {
    int fd = io(OPEN, arg(path), 0, 0);
    assert(fd >= 3);
    unsigned count = 0;
    int n;
    while ((n = io(READ, fd, 2200, 1024)) != 0) {
        assert(n == 512);
        unsigned at = 0;
        while (at < 512) {
            unsigned rec = pdp_load(2202+at, 1), len = pdp_load(2204+at, 1);
            assert(rec >= 8 && len+7 <= rec && !(rec % 4));
            char file[64];
            assert(!guest_string(file, sizeof file, 2206+at));
            assert(strlen(file) == len);
            if (count < 2) assert(!strcmp(file, count ? ".." : "."));
            ++count;
            at += rec;
        }
        assert(at == 512);
    }
    assert(!io(CLOSE, fd, 0, 0));
    return count;
}
static void files(void) {
    assert(dircount("/") == 8 && dircount("/dev") == 11);
    assert(dircount("/bin") == 4 && dircount("/tmp") == 2);
    assert(!io(STAT, arg("/dev/imu0"), 1024, 0) && !samples);
    assert(io(OPEN, arg("/dev/imu0"), 0, 0) == 3 && samples == 1);
    assert(io(READ, 3, 1024, 20) == 2 && !memcmp(mem+1024, "1\n", 2));
    assert(!io(CLOSE, 3, 0, 0));
    assert(!io(CHDIR, arg("/tmp"), 0, 0) && !strcmp(cur->cwd, "/tmp"));
    assert(io(CREAT, arg("abc"), 0, 0) == 3);
    assert(io(FCNTL, 3, 3, 0) == 1);
    assert(io(WRITE, 3, arg("123456"), 6) == 6);
    assert(!io(CLOSE, 3, 0, 0));
    assert(io(OPEN, arg("abc"), 0, 0) == 3);
    assert(io(DUP, 3, 0, 0) == 4);
    assert(io(READ, 3, 1200, 2) == 2 && io(READ, 4, 1202, 5) == 4);
    assert(!memcmp(mem+1200, "123456", 6) && !io(READ, 3, 1202, 5));
    assert(!io(SEEK, 3, 0, 1) && cur->r[1] == 1);
    assert(io(READ, 4, 1201, 3) == 3 && mem[1201] == '2');
    // ed removes its scratch file while still holding a live descriptor.
    assert(!io(UNLINK, arg("abc"), 0, 0));
    assert(io(OPEN, arg("abc"), 0, 0) == -M_ENOENT);
    assert(io(UNLINK, arg("abc"), 0, 0) == -M_ENOENT);
    assert(dircount("/tmp") == 2);
    assert(io(OPEN, arg("abc"), 0x202, 0) == 5); // O_CREAT | O_RDWR
    assert(!io(SEEK, 5, 0, 512) && io(WRITE, 5, arg("xyz"), 3) == 3);
    assert(!io(SEEK, 5, 0, 511) && io(READ, 5, 1300, 4) == 4);
    assert(!memcmp(mem+1300, "\0xyz", 4));
    assert(guest_io(SEEK, 5, 65535, 65534, 2) == 0 && cur->r[1] == 513);
    assert(io(WRITE, 5, arg("a"), 1) == 1 && !io(CLOSE, 5, 0, 0));
    assert(!io(CLOSE, 3, 0, 0) && io(READ, 4, 1204, 2) == 2);
    assert(!io(CLOSE, 4, 0, 0));
    assert(io(OPEN, arg("abc"), 0, 0) == 3);
    assert(!io(SEEK, 3, 0, 512) && io(READ, 3, 1200, 4) == 3);
    assert(!memcmp(mem+1200, "xaz", 3) && !io(CLOSE, 3, 0, 0));
    assert(!io(UNLINK, arg("abc"), 0, 0));
    assert(!io(CHDIR, arg(".././bin/.."), 0, 0) && !strcmp(cur->cwd, "/"));
    for (unsigned i = 0; i < M_FILE_COUNT; ++i) {
        char name[64];
        snprintf(name, sizeof name, "/tmp/%056u", i);
        assert(io(CREAT, arg(name), 0, 0) == 3 && !io(CLOSE, 3, 0, 0));
    }
    assert(dircount("/tmp") == M_FILE_COUNT+2);
    assert(io(OPEN, arg("/bin/ls"), 1, 0) == -M_EROFS);
    assert(io(OPEN, arg("/bin/ls"), 0, 0) == 3 && !io(FSTAT, 3, 3000, 0));
    assert(pdp_load(3004, 1) == 0100555 && pdp_load(3016, 1) == 4);
    assert(!pdp_load(3036, 1) && pdp_load(3038, 1) == 1024);
    assert(io(READ, 3, 65534, 4) == -M_EFAULT);
    assert(io(READ, 3, 4000, 16) == 4 && !memcmp(mem+4000, "abcd", 4));
    assert(!io(CLOSE, 3, 0, 0));
}
static void pipes(void) {
    assert(io(PIPE, 0, 0, 0) == 3 && cur->r[1] == 4);
    assert(io(READ, 3, 4096, 32) == WAIT_IO);
    assert(io(WRITE, 4, 4096, 512) == 256);
    assert(io(WRITE, 4, 4096, 4) == WAIT_IO);
    assert(io(READ, 3, 4096, 32) == 32);
    assert(io(WRITE, 4, 4096, 128) == 32);
    assert(io(READ, 3, 4096, 512) == 256);
    pdp_store(4096, arg("hello"), 1);
    pdp_store(4098, 2, 1);
    pdp_store(4100, 902, 1);
    pdp_store(4102, 3, 1);
    assert(io(WRITEV, 4, 4096, 2) == 5);
    memset(mem+900, 0, 5);
    assert(io(READV, 3, 4096, 2) == 5 && !memcmp(mem+900, "hello", 5));
    assert(io(DUP2, 4, 9, 0) == 9 && !io(CLOSE, 4, 0, 0));
    assert(io(READ, 3, 4096, 512) == WAIT_IO);
    assert(!io(CLOSE, 9, 0, 0) && !io(READ, 3, 4096, 512));
    assert(!io(CLOSE, 3, 0, 0));
    assert(io(READ, 0, 4096, 512) == WAIT_IO);
    bsd->eof = 1;
    assert(!io(READ, 0, 4096, 512) && !bsd->eof);
}
int main(void) {
    guest_io_init();
    files();
    pipes();
    puts("2.11BSD guest descriptors, directories, metadata, pipes and VFS passed");
}
