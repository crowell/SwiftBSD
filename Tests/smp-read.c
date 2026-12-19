// Compare sequential immutable-file read(2) with stock FreeBSD.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/stat.h>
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
    fprintf(stderr, "read probe line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { MAX_CPU = 4, LOOPS = 30000, CHUNK = 16 };
struct interval { int cpu; uint64_t begin, end, digest; };

static uint64_t
microseconds(void)
{
    struct timespec ts;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static uint64_t
fold(uint64_t sum, const unsigned char *bytes, size_t length)
{
    for (size_t i = 0; i < length; ++i) sum = (sum ^ bytes[i]) * UINT64_C(1099511628211);
    return sum;
}

static void
pin(int cpu)
{
    cpuset_t mask, got;
    CPU_ZERO(&mask);
    CPU_SET(cpu, &mask);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(mask), &mask) == 0);
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(got), &got) == 0);
    CHECK(CPU_CMP(&mask, &got) == 0);
}

static int
read_fast(uint64_t values[MAX_CPU], int cpus)
{
    size_t length = sizeof(uint64_t) * MAX_CPU;
    if (sysctlbyname("kern.swiftbsd.smp_fastcalls", values, &length, NULL, 0) == -1) {
        CHECK(errno == ENOENT);
        return 0;
    }
    CHECK(length == sizeof(uint64_t) * (size_t)cpus);
    return 1;
}

static uint64_t
expected_digest(int fd)
{
    unsigned char bytes[4096];
    uint64_t digest = UINT64_C(1469598103934665603);
    for (size_t offset = 0; offset < LOOPS * CHUNK; offset += sizeof(bytes)) {
        size_t count = LOOPS * CHUNK - offset;
        if (count > sizeof(bytes)) count = sizeof(bytes);
        CHECK(pread(fd, bytes, count, (off_t)offset) == (ssize_t)count);
        digest = fold(digest, bytes, count);
    }
    return digest;
}

static void
edges(int fd, off_t size)
{
    unsigned char bytes[CHUNK];
    int alias = dup(fd);
    CHECK(alias >= 0 && lseek(alias, CHUNK, SEEK_SET) == CHUNK);
    CHECK(lseek(fd, 0, SEEK_CUR) == CHUNK);
    CHECK(close(alias) == 0 && lseek(fd, 0, SEEK_SET) == 0);

    errno = 0;
    CHECK(syscall(SYS_read, fd, (void *)(uintptr_t)1, CHUNK) == -1 && errno == EFAULT);
    CHECK(lseek(fd, 0, SEEK_CUR) == 0);
    CHECK(lseek(fd, size - 8, SEEK_SET) == size - 8);
    CHECK(read(fd, bytes, sizeof(bytes)) == 8);
    CHECK(lseek(fd, 0, SEEK_CUR) == size);
    errno = EBUSY;
    CHECK(read(fd, bytes, sizeof(bytes)) == 0 && errno == EBUSY);
    CHECK(lseek(fd, 0, SEEK_SET) == 0);
}

static void
child(int cpu, int mode, int gate, int ready, int report)
{
    if (mode != 2) pin(cpu);
    int fd = open("/lib/libc.so.7", O_RDONLY);
    CHECK(fd >= 0);
    struct stat st;
    CHECK(fstat(fd, &st) == 0 && st.st_size >= LOOPS * CHUNK);
    edges(fd, st.st_size);
    uint64_t expected = expected_digest(fd);
    CHECK(lseek(fd, 0, SEEK_CUR) == 0);
    CHECK(write(ready, "r", 1) == 1);
    char token;
    CHECK(read(gate, &token, 1) == 0);
    unsigned char bytes[CHUNK];
    uint64_t digest = UINT64_C(1469598103934665603);
    struct interval result = { .cpu = cpu, .begin = microseconds() };
    for (int i = 0; i < LOOPS; ++i) {
        errno = EBUSY;
        ssize_t n = mode == 0 ? read(fd, bytes, sizeof(bytes)) :
            mode == 3 ? pread(fd, bytes, sizeof(bytes), i * CHUNK) :
            syscall(SYS_read, fd, bytes, sizeof(bytes));
        CHECK(n == (ssize_t)sizeof(bytes) && errno == EBUSY);
        digest = fold(digest, bytes, sizeof(bytes));
    }
    result.end = microseconds();
    result.digest = digest;
    CHECK(digest == expected && lseek(fd, 0, SEEK_CUR) ==
          (mode == 3 ? 0 : LOOPS * CHUNK));
    CHECK(write(report, &result, sizeof(result)) == sizeof(result));
    CHECK(close(fd) == 0);
    _exit(cpu + 1);
}

static void
run(int cpus, int mode)
{
    int gate[2], ready[2], report[2];
    pid_t children[MAX_CPU];
    uint64_t before[MAX_CPU] = {0}, after[MAX_CPU] = {0};
    CHECK(pipe(gate) == 0 && pipe(ready) == 0 && pipe(report) == 0);
    for (int cpu = 0; cpu < cpus; ++cpu) {
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (pid == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0 && close(report[0]) == 0);
            child(cpu, mode, gate[0], ready[1], report[1]);
        }
        children[cpu] = pid;
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0 && close(report[1]) == 0);
    char token[MAX_CPU];
    for (int i = 0; i < cpus; ++i) CHECK(read(ready[0], &token[i], 1) == 1);
    int has_fast = read_fast(before, cpus);
    CHECK(close(gate[1]) == 0 && close(ready[0]) == 0);
    uint64_t first = UINT64_MAX, last = 0, overlap_first = 0, overlap_last = UINT64_MAX;
    for (int i = 0; i < cpus; ++i) {
        struct interval value;
        CHECK(read(report[0], &value, sizeof(value)) == sizeof(value));
        CHECK(value.cpu >= 0 && value.cpu < cpus && value.end > value.begin);
        first = value.begin < first ? value.begin : first;
        last = value.end > last ? value.end : last;
        overlap_first = value.begin > overlap_first ? value.begin : overlap_first;
        overlap_last = value.end < overlap_last ? value.end : overlap_last;
    }
    CHECK(close(report[0]) == 0);
    for (int cpu = 0; cpu < cpus; ++cpu) {
        int status;
        CHECK(waitpid(children[cpu], &status, 0) == children[cpu]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == cpu + 1);
    }
    CHECK(last > first && (cpus == 1 || overlap_last > overlap_first));
    static const char *names[] = {"direct", "indirect", "unpinned", "pread-control"};
    printf("read mode=%s workers=%d calls=%d wall-us=%ju overlap-us=%ju\n",
           names[mode], cpus, LOOPS * cpus, (uintmax_t)(last - first),
           (uintmax_t)(overlap_last > overlap_first ? overlap_last - overlap_first : 0));
    if (has_fast) {
        CHECK(read_fast(after, cpus));
        printf("fastcalls");
        for (int i = 0; i < cpus; ++i) {
            CHECK(after[i] >= before[i]);
            printf(" %ju", (uintmax_t)(after[i] - before[i]));
        }
        putchar('\n');
    }
}

// fork inherits one open description. Even with private descriptor tables,
// simultaneous reads must consume distinct ranges of its shared offset.
static void
shared_description(int cpus)
{
    int fd = open("/lib/libc.so.7", O_RDONLY);
    CHECK(fd >= 0);
    const off_t start = 4096;
    unsigned char expected[MAX_CPU * CHUNK];
    CHECK(pread(fd, expected, cpus * CHUNK, start + cpus * CHUNK) == cpus * CHUNK);
    for (int i = 0; i < cpus; ++i) {
        for (int j = i + 1; j < cpus; ++j) {
            CHECK(memcmp(expected + i * CHUNK, expected + j * CHUNK, CHUNK) != 0);
        }
    }
    CHECK(lseek(fd, start, SEEK_SET) == start);
    int gate[2], ready[2], report[2];
    pid_t children[MAX_CPU];
    CHECK(pipe(gate) == 0 && pipe(ready) == 0 && pipe(report) == 0);
    for (int i = 0; i < cpus; ++i) {
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (pid == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0 && close(report[0]) == 0);
            unsigned char bytes[CHUNK];
            CHECK(read(fd, bytes, sizeof(bytes)) == sizeof(bytes));
            CHECK(write(ready[1], "r", 1) == 1);
            char token;
            CHECK(read(gate[0], &token, 1) == 0);
            CHECK(read(fd, bytes, sizeof(bytes)) == sizeof(bytes));
            CHECK(write(report[1], bytes, sizeof(bytes)) == sizeof(bytes));
            _exit(i + 1);
        }
        children[i] = pid;
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0 && close(report[1]) == 0);
    char token[MAX_CPU];
    for (int i = 0; i < cpus; ++i) CHECK(read(ready[0], &token[i], 1) == 1);
    CHECK(lseek(fd, 0, SEEK_CUR) == start + cpus * CHUNK);
    CHECK(close(gate[1]) == 0 && close(ready[0]) == 0);
    unsigned char seen[MAX_CPU] = {0};
    for (int i = 0; i < cpus; ++i) {
        unsigned char bytes[CHUNK];
        CHECK(read(report[0], bytes, sizeof(bytes)) == sizeof(bytes));
        int match = -1;
        for (int j = 0; j < cpus; ++j) {
            if (memcmp(bytes, expected + j * CHUNK, CHUNK) == 0) match = j;
        }
        CHECK(match >= 0 && !seen[match]);
        seen[match] = 1;
    }
    CHECK(close(report[0]) == 0);
    for (int i = 0; i < cpus; ++i) {
        int status;
        CHECK(waitpid(children[i], &status, 0) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == i + 1);
    }
    CHECK(lseek(fd, 0, SEEK_CUR) == start + 2 * cpus * CHUNK);
    CHECK(close(fd) == 0);
    puts("shared-description read probe passed");
}

int
main(void)
{
    int cpus;
    size_t length = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &length, NULL, 0) == 0 && length == sizeof(cpus));
    CHECK(cpus == 1 || cpus == 4);
    run(cpus, 0);
    run(cpus, 1);
    if (cpus > 1) run(cpus, 2);
    run(cpus, 3);
    shared_description(cpus);
    puts("read SMP probe passed");
    return 0;
}
