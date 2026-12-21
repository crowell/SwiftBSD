// Host tests for mount selection, descriptors and the packed RAM store. The
// full NOR backend and its failure paths are exercised by Tests/flashfs.c.
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "flashfs.h"
#include "mabi.h"
#include "platform.h"
#include "vfs.h"
#include "sensors.h"

static int sensor_reads, sensor_off;
int sensor_line(enum sensor node, char *text, unsigned capacity) {
    if (sensor_off) return -M_ENODEV;
    int n = snprintf(text, capacity, "sample %d %d\n", node, ++sensor_reads);
    assert(n > 0 && (unsigned)n < capacity);
    return 0;
}
static unsigned led, now = 123, out;
static char output[1024];
unsigned milliseconds(void) { return now; }
unsigned led_mode(int mode) {
    if (mode >= 0) led = (unsigned)mode;
    return led;
}
TaskInfo task_info(unsigned slot) {
    assert(slot < TASK_SLOTS);
    if (slot == 0) return (TaskInfo){ .kind = TASK_IDLE };
    if (slot == 1) return (TaskInfo){ 1, TASK_SHELL, 0, 7, 45 };
    if (slot == 3) return (TaskInfo){ ~0u, TASK_USER, 1, ~0u, ~0u };
    return (TaskInfo){0};
}
void uart_write(unsigned char c) {
    assert(out + 1 < sizeof output);
    output[out++] = (char)c;
    output[out] = 0;
}

static unsigned char flash[64];
static int flash_size = -M_ENODEV;
int fs_size(const char *name) {
    assert(!strcmp(name, "tool"));
    return flash_size;
}
int fs_read(const char *name, unsigned offset, unsigned char *dst, unsigned n) {
    int size = fs_size(name);
    if (size < 0) return size;
    if (offset >= (unsigned)size) return 0;
    if (n > (unsigned)size - offset) n = (unsigned)size - offset;
    memcpy(dst, flash + offset, n);
    return (int)n;
}
int fs_write(const char *name, const unsigned char *src, unsigned n, int append) {
    int size = fs_size(name);
    if (size == -M_ENODEV) return size;
    if (!append || size < 0) size = 0;
    assert(n <= sizeof flash - size);
    memcpy(flash + size, src, n);
    flash_size = size + (int)n;
    return (int)n;
}
int fs_remove(const char *name) {
    assert(fs_size(name) >= 0);
    flash_size = -M_ENOENT;
    return 0;
}
int fs_dir(unsigned index, char *name) {
    if (flash_size == -M_ENODEV) return flash_size;
    if (index || flash_size < 0) return 0;
    strcpy(name, "tool");
    return 1;
}
int fs_list(void) { return flash_size == -M_ENODEV ? -M_ENODEV : 0; }
int fs_command(const char *cmd, const char *args) {
    assert(!strcmp(cmd, "cat") && fs_size(args) >= 0);
    for (int i = 0; i < flash_size; ++i) uart_write(flash[i]);
    uart_write('\n');
    return 1;
}

static void check(const char *cmd, const char *args, const char *expected) {
    output[0] = 0;
    out = 0;
    assert(vfs_command(cmd, args) == (expected != NULL));
    if (!expected) expected = "";
    if (strcmp(output, expected)) {
        fprintf(stderr, "%s %s expected [%s], got [%s]\n", cmd, args, expected, output);
        assert(0);
    }
}

static void entry(const char *path, unsigned index, const char *expected) {
    char leaf[M_PATH_MAX + 1];
    memset(leaf, 0xa5, sizeof leaf);
    assert(vfs_dir(path, index, leaf) == 1);
    assert(!strcmp(leaf, expected));
}

static void directories(void) {
    char leaf[M_PATH_MAX + 1];
    assert(vfs_dir(NULL, 0, leaf) == -M_EFAULT);
    assert(vfs_dir("/", 0, NULL) == -M_EFAULT);
    entry(".", 0, "bin");
    entry("/", 4, "tmp");
    assert(vfs_dir("/", 5, leaf) == 0 && vfs_dir("/", ~0u, leaf) == 0);
    entry("/dev", 1, "audio0");
    entry("/dev", 3, "imu0");
    entry("/dev/led", 0, "red");
    assert(vfs_dir("/dev/led", 1, leaf) == 0);
    assert(vfs_dir("/dev/imu0", 0, leaf) == -M_ENOTDIR);
    assert(vfs_dir("/dev/audio0", 0, leaf) == -M_ENOTDIR);
    assert(sensor_reads == 0);
    entry("/proc", 0, "uptime");
    entry("/proc", 1, "0");
    entry("/proc", 3, "4294967295");
    assert(vfs_dir("/proc", 4, leaf) == 0);
    entry("/proc/1", 0, "status");
    assert(vfs_dir("/proc/1/status", 0, leaf) == -M_ENOTDIR);
    assert(vfs_dir("/proc/42", 0, leaf) == -M_ENOENT);
    assert(vfs_dir("/tmp/a", 0, leaf) == -M_ENOENT);
    assert(vfs_dir("/tmp", 0, leaf) == 0);
    assert(vfs_dir("/bin", 0, leaf) == 0);
    assert(vfs_dir("/flash", 0, leaf) == -M_ENODEV);
    assert(vfs_dir("/flash/tool", 0, leaf) == -M_ENODEV);
    int fd = vfs_open_tmp("/tmp/a", 1);
    assert(fd == 3);
    entry("/tmp", 0, "a");
    assert(!vfs_remove_tmp("/tmp/a"));
    assert(vfs_dir("/tmp", 0, leaf) == 0);
    assert(!vfs_close(fd));
}

static void paths(void) {
    check("cat", "file", NULL);
    check("ls", "", NULL);
    check("misc", "/dev", NULL);
    check("ls", "/", "bin  dev  flash  proc  tmp\n");
    check("ls", "/proc/", "uptime  0  1  4294967295\n");
    check("ls", "/proc/1", "status\n");
    check("cat", "/proc/1/status", "Pid: 1\nName: shell\nState: running\nRuns: 7\nWork: 45\n");
    check("cat", "/proc/4294967295/status",
          "Pid: 4294967295\nName: user\nState: sleep\nRuns: 4294967295\nWork: 4294967295\n");
    check("cat", "/proc/4294967296/status", "vfs: not found\n");
    check("cat", "/proc/01/status", "vfs: not found\n");
    check("cat", "/proc/11/status", "vfs: not found\n");
    check("cat", "/proc/uptime", "123\n");
    check("write", "/proc/uptime 0", "vfs: read-only\n");
    check("ls", "/dev", "accel0  audio0  gyro0  imu0  led  null  zero\n");
    sensor_off = 1;
    check("cat", "/dev/imu0", "vfs: sensor off\n");
    assert(vfs_open("/dev/audio0", 0) == -M_ENODEV);
    sensor_off = 0;
    check("cat", "/dev/accel0", "sample 1 1\n");
    check("cat", "/dev/gyro0", "sample 2 2\n");
    check("cat", "/dev/imu0", "sample 0 3\n");
    check("write", "/dev/audio0 1", "vfs: read-only\n");
    assert(vfs_open("/dev/imu0", M_O_TRUNC) == -M_EROFS);
    int audio = vfs_open("/dev/audio0", M_O_RDONLY);
    unsigned char sample[32];
    assert(audio == 3 && vfs_read(audio, sample, 4) == 4);
    assert(vfs_read(audio, sample + 4, 20) == 7);
    assert(!memcmp(sample, "sample 3 4\n", 11));
    assert(!vfs_read(audio, sample, sizeof sample) && sensor_reads == 4);
    assert(!vfs_close(audio));
    check("ls", "/dev/led", "red\n");
    check("cat", "/dev/zero", "vfs: invalid argument\n");
    check("write", "/dev/led/red 1", "/dev/led/red: 1 bytes\n");
    check("cat", "/dev/led/red", "1\n");
    check("write", "/dev/led/red junk", "vfs: invalid argument\n");
    check("cat", "/dev/led/red", "1\n");
    check("ls", "/tmp", "(empty)\n");
    check("cat", "/tmp", "vfs: is a directory\n");
    check("ls", "/dev/null", "vfs: not a directory\n");
    check("write", "/tmp/../proc/uptime x", "vfs: invalid argument\n");
    check("write", "/tmp//f x", "vfs: invalid argument\n");
    check("cat", "/tmp/.", "vfs: invalid argument\n");
    check("cat", "/tmp/..", "vfs: invalid argument\n");
    check("rm", "/tmp/none extra", "vfs: invalid argument\n");
    assert(!vfs_installable("/bin/../app") && !vfs_installable("/bin/") &&
           !vfs_installable("/tmp/hi") && !vfs_installable("/flash/.."));
    assert(vfs_installable("/flash/12345678901234567890123"));
    assert(!vfs_installable("/flash/123456789012345678901234"));
    char long_path[M_PATH_MAX + 2] = "/bin/";
    memset(long_path + 5, 'a', M_PATH_MAX - 4);
    long_path[M_PATH_MAX + 1] = 0;
    assert(vfs_open(long_path, 0) == -M_ENAMETOOLONG);
    long_path[M_PATH_MAX] = 0;
    assert(vfs_installable(long_path));
}

static void descriptors(void) {
    unsigned char data[M_IO_MAX];
    int fd = vfs_open("/proc/uptime", M_O_RDONLY);
    assert(fd == 3 && vfs_read(fd, data, 2) == 2);
    now = 45678;
    assert(vfs_read(fd, data + 2, 2) == 2 && !memcmp(data, "123\n", 4));
    assert(vfs_read(fd, data, 5) == 0 && vfs_write(fd, data, 1) == -M_EBADF);
    assert(vfs_close(fd) == 0 && vfs_close(fd) == -M_EBADF);
    assert(vfs_close(~0u) == -M_EBADF && vfs_read(1, data, 0) == -M_EBADF);
    assert(vfs_open("/bin", 0) == -M_EISDIR);
    assert(vfs_open("/tmp/x", 3) == -M_EINVAL);
    assert(vfs_open("/bin/hello", 1) == -M_EROFS && vfs_open("/flash/tool", 2) == -M_EROFS);
    assert(vfs_open("/proc/1/status", 1) == -M_EROFS);
    assert(vfs_open("/tmp/x", 0) == -M_ENOENT);
    assert(vfs_open("/dev/zero", 0) == 3);
    assert(vfs_read(3, data, M_IO_MAX + 1) == -M_EINVAL);
    assert(vfs_read(3, data, sizeof data) == (int)sizeof data);
    for (unsigned i = 0; i < sizeof data; ++i) assert(data[i] == 0);
    assert(vfs_open("/dev/null", 0) == 4 && vfs_read(4, data, sizeof data) == 0);
    assert(vfs_open("/dev/null", 1) == 5 && vfs_write(5, data, sizeof data) == (int)sizeof data);
    assert(vfs_open("/dev/led/red", 1) == 6);
    assert(vfs_write(6, (const unsigned char *)"0\n", 2) == 2 && led == 0);
    assert(vfs_write(6, (const unsigned char *)"2", 1) == -M_EINVAL);
    assert(vfs_open("/dev/led/red", 0) == 7 && vfs_read(7, data, 5) == 2 && !memcmp(data, "0\n", 2));
    assert(vfs_open("/tmp/x", 1) == -M_EMFILE);
    vfs_close_all();
    assert(vfs_open("/tmp/x", 0) == -M_ENOENT);
    for (unsigned i = 3; i < 8; ++i) assert(vfs_close(i) == -M_EBADF);
}

static void files_test(void) {
    static const unsigned char image[] = { 0x7f, 'E', 'L', 'F', 0, 0xff, 9, 0 };
    unsigned char data[16];
    assert(vfs_install("/bin/demo", image, sizeof image) == 0);
    assert(vfs_install("/tmp/demo", image, sizeof image) == -M_EACCES);
    assert(vfs_fetch("/bin/demo", data, 4) == -M_EFBIG);
    check("ls", "/bin", "demo 8\n");
    check("cat", "/bin/demo", "?ELF????\n");
    check("write", "/tmp/n hi", "/tmp/n: 2 bytes\n");
    check("append", "/tmp/n !", "/tmp/n: 3 bytes\n");
    check("ls", "/tmp", "n 3\n");
    char leaf[M_PATH_MAX + 1];
    entry("/tmp", 0, "n");
    entry("/bin", 0, "demo");
    assert(!vfs_dir("/tmp", 1, leaf));
    assert(vfs_dir("/tmp/n", 0, leaf) == -M_ENOTDIR);
    assert(vfs_dir("/bin/demo", 0, leaf) == -M_ENOTDIR);
    check("cat", "/tmp/n", "hi!\n");
    assert(vfs_open("/tmp/n", 0) == 3 && vfs_read(3, data, 1) == 1 && *data == 'h');
    check("rm", "/tmp/n", "vfs: busy\n");
    assert(vfs_remove_tmp("/tmp/n") == -M_EBUSY);
    assert(vfs_remove_tmp("/bin/demo") == -M_EROFS);
    assert(vfs_remove_tmp("/flash/tool") == -M_EROFS);
    check("rm", "/bin/demo", "removed\n"); // compaction preserves the live handle
    assert(vfs_install("/bin/demo", image, sizeof image) == 0);
    assert(vfs_open("/tmp/n", 2) == 4 && vfs_write(4, image, sizeof image) == 8);
    assert(vfs_read(3, data, sizeof data) == 10 && !memcmp(data + 2, image, 8));
    assert(vfs_open("/tmp/n", 1) == 5 && vfs_write(5, image, 2) == 2);
    assert(vfs_read(3, data, 1) == 0 && vfs_read(5, data, 1) == -M_EBADF);
    assert(vfs_write(4, image + 2, 6) == 6);
    assert(vfs_open("/tmp/n", 0) == 6 && vfs_read(6, data, 10) == 8 && !memcmp(data, image, 8));
    assert(vfs_install("/bin/demo", image, ~0u) == -M_ENOSPC);
    assert(vfs_fetch("/bin/demo", data, 16) == 8 && !memcmp(data, image, 8));
    vfs_close_all();
    assert(!vfs_remove_tmp("/tmp/n"));
    assert(vfs_remove_tmp("/tmp/n") == -M_ENOENT);
    static unsigned char big[32768];
    memset(big, 0x55, sizeof big);
    assert(vfs_install("/bin/full", big, sizeof big) == -M_ENOSPC);
    assert(vfs_fetch("/bin/full", data, 16) == -M_ENOENT);
    assert(vfs_install("/bin/full", big, sizeof big - 8) == 0);
    assert(vfs_install("/bin/demo", big, 9) == -M_ENOSPC);
    assert(vfs_fetch("/bin/demo", data, 16) == 8 && !memcmp(data, image, 8));
    check("rm", "/bin/demo", "removed\n");
    assert(vfs_install("/bin/full", big, sizeof big) == 0);
    memset(big, 0, sizeof big);
    assert(vfs_fetch("/bin/full", big, sizeof big) == (int)sizeof big);
    for (unsigned i = 0; i < sizeof big; ++i) assert(big[i] == 0x55);
    check("rm", "/bin/full", "removed\n");
    char name[32];
    for (unsigned i = 0; i < 32; ++i) {
        snprintf(name, sizeof name, "/bin/%u", i);
        assert(!vfs_install(name, image, 8));
    }
    assert(vfs_install("/bin/extra", image, 8) == -M_ENOSPC);
    entry("/bin", 31, "31");
    assert(vfs_dir("/bin", 32, leaf) == 0);
}

static void flash_test(void) {
    unsigned char data[16];
    static const unsigned char input[4] = { 9, 0, 10, 0 };
    check("ls", "/flash", "vfs: flash not mounted\n");
    assert(vfs_install("/flash/tool", input, 4) == -M_ENODEV);
    flash_size = -M_ENOENT;
    assert(vfs_install("/flash/tool", input, 4) == 0);
    char leaf[M_PATH_MAX + 1];
    entry("/flash", 0, "tool");
    assert(vfs_dir("/flash", 1, leaf) == 0);
    assert(vfs_dir("/flash/tool", 0, leaf) == -M_ENOTDIR);
    assert(vfs_fetch("/flash/tool", data, 3) == -M_EFBIG);
    assert(vfs_fetch("/flash/tool", data, 4) == 4 && !memcmp(data, input, 4));
    assert(vfs_open("/flash/tool", 0) == 3);
    assert(vfs_read(3, data, 2) == 2 && vfs_read(3, data + 2, 10) == 2 && !memcmp(data, input, 4));
    assert(vfs_close(3) == 0);
    check("write", "/flash/tool hi", "/flash/tool: 2 bytes\n");
    check("append", "/flash/tool !", "/flash/tool: 3 bytes\n");
    check("cat", "/flash/tool", "hi!\n");
    check("rm", "/flash/tool", "removed\n");
    assert(vfs_fetch("/flash/tool", data, 16) == -M_ENOENT);
}

int main(void) {
    directories();
    paths();
    descriptors();
    files_test();
    flash_test();
    puts("SwiftBSD-M VFS paths, process snapshots, device nodes, descriptors, RAM and flash passed");
}
