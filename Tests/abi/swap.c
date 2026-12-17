// Exercise FreeBSD swap control on a private memory disk. The reference
// runner creates md1 in its disposable QEMU guest. Never use a host disk.
#include <sys/param.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/capsicum.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <vm/vm_param.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "swap line %d: %s, errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define ERROR(call, e) CHECK((call) == -1 && errno == (e))
#define DEVICE "/dev/md1"
#define SIZE (14 * 1024 * 1024)

static int
status(int active, int used)
{
    uint64_t total;
    int count;
    size_t size = sizeof(total);
    CHECK(sysctlbyname("vm.swap_total", &total, &size, NULL, 0) == 0);
    CHECK(size == sizeof(total) && total == active * SIZE);
    size = sizeof(count);
    CHECK(sysctlbyname("vm.nswapdev", &count, &size, NULL, 0) == 0);
    CHECK(size == sizeof(count) && count == active);
    int mib[CTL_MAXNAME];
    size = nitems(mib);
    CHECK(sysctlnametomib("vm.swap_info", mib, &size) == 0 && size < nitems(mib));
    mib[size] = 0;
    struct xswdev info;
    size_t len = sizeof(info);
    if (!active) {
        ERROR(sysctl(mib, size + 1, &info, &len, NULL, 0), ENOENT);
        return 0;
    }
    CHECK(sysctl(mib, size + 1, &info, &len, NULL, 0) == 0);
    CHECK(len == sizeof(info) && info.xsw_version == XSWDEV_VERSION);
    CHECK(info.xsw_nblks == SIZE / 4096);
    struct stat st;
    CHECK(stat(DEVICE, &st) == 0 && st.st_rdev == info.xsw_dev);
    // FreeBSD's daemon may defer pageout, SwiftBSD migrates synchronously.
    if (!getenv("STOCK_FREEBSD_TEST") && used >= 0) CHECK(info.xsw_used == used);
    mib[size] = 1;
    ERROR(sysctl(mib, size + 1, &info, &len, NULL, 0), ENOENT);
    return 0;
}

static int
unprivileged(void)
{
    CHECK(setuid(65534) == 0);
    ERROR(swapon("/not-there"), EPERM);
    ERROR(swapoff("/not-there", 2), EPERM);
    ERROR(swapoff(DEVICE, 0), EPERM);
    CHECK(cap_enter() == 0);
    ERROR(swapon(DEVICE), ECAPMODE);
    ERROR(swapoff(DEVICE, 0), ECAPMODE);
    return 0;
}

int
main(void)
{
    char ident[128];
    size_t len = sizeof(ident);
    CHECK(sysctlbyname("kern.ident", ident, &len, NULL, 0) == 0);
    CHECK(!strcmp(ident, "SwiftBSD") || getenv("STOCK_FREEBSD_TEST"));
    CHECK(status(0, 0) == 0);
    ERROR(swapon("/no-such-provider"), ENOENT);
    ERROR(swapoff("/no-such-provider", 0), ENOENT);
    ERROR(swapoff("/no-such-provider", 2), EINVAL);
    ERROR(swapon((const char *)1), EFAULT);
    ERROR(swapoff((const char *)1, 0), EFAULT);
    ERROR(swapon("/dev/null"), ENOTBLK);
    ERROR(swapon("/bin/sh"), ENOTBLK);
    ERROR(swapon("/tmp"), ENOTBLK);
    ERROR(swapoff("/tmp", 0), EINVAL);
    ERROR(swapoff(DEVICE, SWAPOFF_FORCE), EINVAL);
    CHECK(symlink(DEVICE, "/tmp/swap-link") == 0);
    CHECK(swapon("/tmp/swap-link") == 0);
    ERROR(swapon(DEVICE), EBUSY);
    ERROR(swapoff(DEVICE, 2), EINVAL);
    CHECK(status(1, 0) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) _exit(unprivileged());
    int result;
    CHECK(waitpid(child, &result, 0) == child && result == 0);

    const size_t n = 3 * 4096;
    unsigned char *p = mmap(NULL, n, PROT_READ | PROT_WRITE,
        MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(p != MAP_FAILED);
    memset(p, 0x3a, n);
    CHECK(mlock(p + 4096, 4096) == 0);
    CHECK(madvise(p, n, MADV_DONTNEED) == 0);
    CHECK(status(1, 2) == 0);
    CHECK(p[0] == 0x3a && p[4096] == 0x3a && p[n - 1] == 0x3a);
    p[n - 1] = 0xab;
    CHECK(mprotect(p, 4096, PROT_NONE) == 0);
    child = fork();
    CHECK(child >= 0);
    if (!child) {
        CHECK(p[n - 1] == 0xab);
        p[n - 1] = 0xcd;
        CHECK(swapoff("/tmp/swap-link", 0) == 0);
        CHECK(p[n - 1] == 0xcd);
        _exit(0);
    }
    CHECK(waitpid(child, &result, 0) == child && result == 0);
    CHECK(status(0, 0) == 0);
    CHECK(mprotect(p, 4096, PROT_READ | PROT_WRITE) == 0);
    for (size_t i = 0; i + 1 < n; i++) CHECK(p[i] == 0x3a);
    CHECK(p[n - 1] == 0xab);
    CHECK(munlock(p + 4096, 4096) == 0);
    CHECK(swapon(DEVICE) == 0);
    CHECK(madvise(p, n, MADV_DONTNEED) == 0);
    CHECK(status(1, 3) == 0);
    CHECK(munmap(p, n) == 0 && status(1, 0) == 0);
    CHECK(swapoff(DEVICE, SWAPOFF_FORCE) == 0);
    CHECK(swapon(DEVICE) == 0);
    CHECK(syscall(SYS_freebsd13_swapoff, DEVICE) == 0);
    CHECK(unlink("/tmp/swap-link") == 0 && status(0, 0) == 0);
    puts("swap probe passed");
    return 0;
}
