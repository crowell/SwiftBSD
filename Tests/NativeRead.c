// Installed UFS sequential read: compare the same binary with stock FreeBSD.
#include <sys/capsicum.h>
#include <sys/cpuset.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "NativeRead:%d %s errno=%d\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { FILE_SIZE = 256, LOOPS = 10000, MAX_CPU = 4 };
static unsigned char expected[FILE_SIZE];

static uint64_t
microseconds(void)
{
    struct timespec now;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    return (uint64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static int
fastcalls(uint64_t values[MAX_CPU], int cpus)
{
    size_t size = sizeof(uint64_t) * cpus;
    return sysctlbyname("kern.swiftbsd.smp_fastcalls", values, &size, NULL, 0) == 0 &&
        size == sizeof(uint64_t) * (size_t)cpus;
}

static void
pin(int cpu)
{
    cpuset_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1,
        sizeof(set), &set) == 0);
}

static void
edges(const char *name)
{
    unsigned char value;
    int fd = open(name, O_RDONLY);
    CHECK(fd >= 0);
    int alias = dup(fd);
    CHECK(alias >= 0);
    CHECK(read(alias, &value, 1) == 1 && value == expected[0]);
    CHECK(lseek(fd, 0, SEEK_CUR) == 1);
    CHECK(close(alias) == 0);
    CHECK(lseek(fd, 0, SEEK_SET) == 0);
    errno = 0;
    CHECK(syscall(SYS_read, fd, (void *)(uintptr_t)1, 1) == -1 && errno == EFAULT);
    CHECK(lseek(fd, 0, SEEK_CUR) == 0);
    CHECK(lseek(fd, FILE_SIZE - 1, SEEK_SET) == FILE_SIZE - 1);
    unsigned char tail[8];
    CHECK(read(fd, tail, sizeof(tail)) == 1 && tail[0] == expected[FILE_SIZE - 1]);
    CHECK(lseek(fd, 0, SEEK_CUR) == FILE_SIZE);
    CHECK(read(fd, &value, 1) == 0);
    CHECK(lseek(fd, 0, SEEK_SET) == 0);
    CHECK(read(fd, NULL, 0) == 0);
    CHECK(lseek(fd, 0, SEEK_CUR) == 0);

    // A rights-limited descriptor must be handled by the normal BSP path.
    pid_t limited = fork();
    CHECK(limited >= 0);
    if (limited == 0) {
        int restricted = open(name, O_RDONLY);
        CHECK(restricted >= 0);
        cap_rights_t rights;
        CHECK(cap_rights_limit(restricted, cap_rights_init(&rights, CAP_READ)) == 0);
        CHECK(read(restricted, &value, 1) == 1 && value == expected[0]);
        _exit(0);
    }
    int limited_status;
    CHECK(waitpid(limited, &limited_status, 0) == limited &&
        WIFEXITED(limited_status) && WEXITSTATUS(limited_status) == 0);

    // The open description, rather than the integer fd, owns the offset.
    int ready[2], gate[2], result[2];
    CHECK(pipe(ready) == 0 && pipe(gate) == 0 && pipe(result) == 0);
    pid_t children[2];
    for (int i = 0; i < 2; ++i) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(ready[0]) == 0 && close(gate[1]) == 0 && close(result[0]) == 0);
            CHECK(write(ready[1], "r", 1) == 1);
            CHECK(read(gate[0], &value, 1) == 0);
            CHECK(read(fd, &value, 1) == 1);
            CHECK(write(result[1], &value, 1) == 1);
            _exit(0);
        }
    }
    CHECK(close(ready[1]) == 0 && close(gate[0]) == 0 && close(result[1]) == 0);
    for (int i = 0; i < 2; ++i) CHECK(read(ready[0], &value, 1) == 1);
    CHECK(close(gate[1]) == 0);
    unsigned char seen[2] = {0};
    for (int i = 0; i < 2; ++i) {
        CHECK(read(result[0], &value, 1) == 1 && value < 2 && !seen[value]);
        seen[value] = 1;
    }
    for (int i = 0; i < 2; ++i) {
        int status;
        CHECK(waitpid(children[i], &status, 0) == children[i] &&
            WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    CHECK(lseek(fd, 0, SEEK_CUR) == 2);
    CHECK(close(ready[0]) == 0 && close(result[0]) == 0 && close(fd) == 0);
}

static void
readers(const char *name, int cpus, int indirect)
{
    int ready[2], gate[2];
    CHECK(pipe(ready) == 0 && pipe(gate) == 0);
    pid_t children[MAX_CPU];
    for (int cpu = 0; cpu < cpus; ++cpu) {
        children[cpu] = fork();
        CHECK(children[cpu] >= 0);
        if (children[cpu] == 0) {
            CHECK(close(ready[0]) == 0 && close(gate[1]) == 0);
            pin(cpu);
            int fd = open(name, O_RDONLY);
            CHECK(fd >= 0);
            unsigned char *out = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                MAP_ANON | MAP_PRIVATE, -1, 0);
            CHECK(out != MAP_FAILED);
            out[0] = 0;
            CHECK(write(ready[1], "r", 1) == 1);
            CHECK(read(gate[0], out, 1) == 0);
            uint64_t start = microseconds();
            uint64_t digest = UINT64_C(1469598103934665603);
            uint64_t expected_digest = digest;
            for (int i = 0; i < LOOPS; ++i) {
                if (i != 0 && i % FILE_SIZE == 0) CHECK(lseek(fd, 0, SEEK_SET) == 0);
                ssize_t count = indirect ? syscall(SYS_read, fd, out, 1) : read(fd, out, 1);
                CHECK(count == 1 && out[0] == expected[i % FILE_SIZE]);
                digest = (digest ^ out[0]) * UINT64_C(1099511628211);
                expected_digest = (expected_digest ^ expected[i % FILE_SIZE]) *
                    UINT64_C(1099511628211);
            }
            CHECK(digest == expected_digest);
            printf("native read CPU%d %s worker-us=%ju digest=%ju\n", cpu,
                indirect ? "indirect" : "direct", (uintmax_t)(microseconds() - start),
                (uintmax_t)digest);
            fflush(stdout);
            CHECK(lseek(fd, 0, SEEK_CUR) == LOOPS % FILE_SIZE);
            _exit(0);
        }
    }
    CHECK(close(ready[1]) == 0 && close(gate[0]) == 0);
    unsigned char token;
    for (int cpu = 0; cpu < cpus; ++cpu) CHECK(read(ready[0], &token, 1) == 1);
    uint64_t before[MAX_CPU] = {0}, after[MAX_CPU] = {0};
    int swift = fastcalls(before, cpus);
    uint64_t start = microseconds();
    CHECK(close(gate[1]) == 0);
    for (int cpu = 0; cpu < cpus; ++cpu) {
        int status;
        CHECK(waitpid(children[cpu], &status, 0) == children[cpu] &&
            WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    printf("native read %d workers %s wall-us=%ju\n", cpus,
        indirect ? "indirect" : "direct", (uintmax_t)(microseconds() - start));
    if (swift && cpus > 1) {
        CHECK(fastcalls(after, cpus));
        for (int cpu = 1; cpu < cpus; ++cpu) {
#ifndef ALLOW_SERIAL_BASELINE
            CHECK(after[cpu] - before[cpu] > 1000);
#endif
            printf("native read CPU%d fastcalls=%ju\n", cpu,
                (uintmax_t)(after[cpu] - before[cpu]));
        }
    }
    CHECK(close(ready[0]) == 0);
}

int
main(int argc, char **argv)
{
    CHECK(argc == 1 || (argc == 2 && !strcmp(argv[1], "core")));
    int cpus = 0;
    size_t size = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &size, NULL, 0) == 0 &&
        size == sizeof(cpus) && cpus >= 1 && cpus <= MAX_CPU);
    for (int i = 0; i < FILE_SIZE; ++i) expected[i] = (unsigned char)i;
    char name[] = "tiny-read.XXXXXX";
    int rw = mkstemp(name);
    CHECK(rw >= 0 && write(rw, expected, FILE_SIZE) == FILE_SIZE && fsync(rw) == 0);
    edges(name);
    readers(name, cpus, 0);
    readers(name, cpus, 1);

    // A native shared mapping can change file contents without a syscall.
    // The worker snapshot must be excluded until the mapping disappears.
    if (cpus > 1) pin(1);
    int ro = open(name, O_RDONLY);
    CHECK(ro >= 0);
    unsigned char *mapped = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
        MAP_SHARED, rw, 0);
    CHECK(mapped != MAP_FAILED);
    uint64_t before[MAX_CPU] = {0}, after[MAX_CPU] = {0};
    int swift = fastcalls(before, cpus);
    unsigned char value;
    for (int i = 0; i < 1000; ++i) {
        mapped[0] = i & 1 ? 0 : 1;
        CHECK(lseek(ro, 0, SEEK_SET) == 0);
        CHECK(read(ro, &value, 1) == 1 && value == mapped[0]);
    }
    if (swift) {
        CHECK(fastcalls(after, cpus));
        for (int cpu = 0; cpu < cpus; ++cpu) CHECK(after[cpu] - before[cpu] < 32);
    }
    CHECK(msync(mapped, 4096, MS_SYNC) == 0 && munmap(mapped, 4096) == 0);

    // Reusing an fd number must never reuse its frozen bytes or offset.
    char other[] = "tiny-other.XXXXXX";
    int different = mkstemp(other);
    CHECK(different >= 0 && write(different, "Z", 1) == 1);
    CHECK(dup2(different, ro) == ro);
    CHECK(lseek(ro, 0, SEEK_SET) == 0 && read(ro, &value, 1) == 1 && value == 'Z');
    CHECK(close(different) == 0 && close(ro) == 0 && close(rw) == 0);
    CHECK(unlink(name) == 0 && unlink(other) == 0);
    puts("Native tiny read passed");
    return 0;
}
