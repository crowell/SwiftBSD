// Compare explicit-offset reads from the same ELF on stock FreeBSD and
// SwiftBSD. SwiftBSD's AP path may use only immutable base-image bytes and
// private resident output pages; all other cases must retain BSP semantics.
#include <sys/capsicum.h>
#include <sys/cpuset.h>
#include <sys/mman.h>
#include <sys/param.h>
#include <sys/resource.h>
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
    fprintf(stderr, "pread SMP failure at line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { ITERATIONS = 30000, MAX_CPUS = 4 };
static const unsigned char magic[4] = {0x7f, 'E', 'L', 'F'};

struct sample {
    unsigned long ticks[MAX_CPUS][CPUSTATES];
    uint64_t fast[MAX_CPUS];
    int has_fast;
    uint64_t usec;
};

struct interval { uint64_t start, end; int id; };

static uint64_t
microseconds(void)
{
    struct timespec ts;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static void
sample(struct sample *s, int cpus)
{
    size_t length = sizeof(s->ticks[0]) * cpus;
    CHECK(sysctlbyname("kern.cp_times", s->ticks, &length, NULL, 0) == 0 &&
        length == sizeof(s->ticks[0]) * cpus);
    length = sizeof(s->fast);
    s->has_fast = sysctlbyname("kern.swiftbsd.smp_fastcalls", s->fast, &length, NULL, 0) == 0;
    CHECK((s->has_fast && length == sizeof(uint64_t) * cpus) ||
        (!s->has_fast && errno == ENOENT));
    s->usec = microseconds();
}

static void
edges(const char *path)
{
    unsigned char bytes[16] = {0};
    int fd = open(path, O_RDONLY);
    CHECK(fd >= 0);
    CHECK(lseek(fd, 7, SEEK_SET) == 7);
    CHECK(pread(fd, bytes, 4, 0) == 4 && memcmp(bytes, magic, 4) == 0);
    CHECK(lseek(fd, 0, SEEK_CUR) == 7);
    memset(bytes, 0, sizeof(bytes));
    CHECK(syscall(SYS_pread, fd, bytes, 4, 0) == 4 && memcmp(bytes, magic, 4) == 0);
    CHECK(pread(fd, NULL, 0, 0) == 0);
    CHECK(pread(fd, (void *)(uintptr_t)1, 1, 1LL << 40) == 0);
    errno = 0;
    CHECK(pread(fd, bytes, 1, -1) == -1 && errno == EINVAL);
    errno = 0;
    CHECK(pread(fd, (void *)(uintptr_t)1, 4, 0) == -1 && errno == EFAULT);

    // SwiftBSD conservatively records any cap_rights_limit on the process.
    // Test restricted rights in a child so the later workers retain their
    // ordinary unrestricted descriptor table.
    pid_t restricted = fork();
    CHECK(restricted >= 0);
    if (restricted == 0) {
        int limited = open(path, O_RDONLY);
        CHECK(limited >= 0);
        cap_rights_t rights;
        CHECK(cap_rights_limit(limited, cap_rights_init(&rights, CAP_READ)) == 0);
        errno = 0;
        CHECK(pread(limited, bytes, 4, 0) == -1 && errno == ENOTCAPABLE);
        CHECK(close(limited) == 0);
        _exit(0);
    }
    int status;
    CHECK(waitpid(restricted, &status, 0) == restricted &&
        WIFEXITED(status) && WEXITSTATUS(status) == 0);

    char name[] = "/tmp/smppread.XXXXXX";
    int mutable = mkstemp(name);
    CHECK(mutable >= 0 && unlink(name) == 0);
    CHECK(write(mutable, "mutable", 7) == 7);
    CHECK(dup2(mutable, fd) == fd);
    CHECK(pread(fd, bytes, 7, 0) == 7 && memcmp(bytes, "mutable", 7) == 0);
    CHECK(close(fd) == 0 && close(mutable) == 0);
    puts("pread edges: offset/EOF/EFAULT/Capsicum/fd reuse verified");
}

static void
worker(int id, int gate, int ready, int report, const char *path, int indirect,
    unsigned char *cow)
{
    cpuset_t set, got;
    CPU_ZERO(&set);
    CPU_SET(id, &set);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(set), &set) == 0);
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(got), &got) == 0);
    CHECK(CPU_CMP(&set, &got) == 0);
    int fd = open(path, O_RDONLY);
    CHECK(fd >= 0);
    // This page belongs to the parent. A worker must return the first
    // copyout to the BSP so normal COW splitting happens.
    CHECK(pread(fd, cow, 4, 0) == 4 && memcmp(cow, magic, 4) == 0);
    unsigned char *output = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
        MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(output != MAP_FAILED);
    memset(output, 0, 4096);
    CHECK(write(ready, "r", 1) == 1);
    unsigned char token;
    CHECK(read(gate, &token, 1) == 0);
    struct interval result = {.id = id, .start = microseconds()};
    for (int i = 0; i < ITERATIONS; i++) {
        ssize_t n = indirect ? syscall(SYS_pread, fd, output, 128, 0) :
            pread(fd, output, 128, 0);
        CHECK(n == 128 && memcmp(output, magic, 4) == 0);
    }
    result.end = microseconds();
    CHECK(result.end > result.start);
    CHECK(write(report, &result, sizeof(result)) == sizeof(result));
    CHECK(close(fd) == 0 && munmap(output, 4096) == 0);
    _exit(id + 1);
}

static void
run(int cpus, int count, int indirect, const char *path)
{
    int gate[2], ready[2], reports[2], status;
    pid_t children[MAX_CPUS];
    struct sample before, after;
    uint64_t system = 0;
    unsigned char *cow = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
        MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(cow != MAP_FAILED);
    memset(cow, 0x5a, 4096);
    CHECK(pipe(gate) == 0 && pipe(ready) == 0 && pipe(reports) == 0);
    for (int i = 0; i < count; i++) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0 && close(reports[0]) == 0);
            worker(i, gate[0], ready[1], reports[1], path, indirect, cow);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0 && close(reports[1]) == 0);
    unsigned char token;
    for (int i = 0; i < count; i++) CHECK(read(ready[0], &token, 1) == 1);
    CHECK(close(ready[0]) == 0);
    sample(&before, cpus);
    CHECK(close(gate[1]) == 0);
    for (int i = 0; i < count; i++) {
        struct rusage usage;
        CHECK(wait4(children[i], &status, 0, &usage) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == i + 1);
        system += (uint64_t)usage.ru_stime.tv_sec * 1000000 + usage.ru_stime.tv_usec;
    }
    sample(&after, cpus);
    uint64_t first = UINT64_MAX, last = 0, overlap_start = 0, overlap_end = UINT64_MAX;
    int seen = 0;
    for (int i = 0; i < count; i++) {
        struct interval interval;
        CHECK(read(reports[0], &interval, sizeof(interval)) == sizeof(interval));
        CHECK(interval.id >= 0 && interval.id < count && !(seen & (1 << interval.id)));
        seen |= 1 << interval.id;
        if (interval.start < first) first = interval.start;
        if (interval.end > last) last = interval.end;
        if (interval.start > overlap_start) overlap_start = interval.start;
        if (interval.end < overlap_end) overlap_end = interval.end;
    }
    CHECK(close(reports[0]) == 0 && seen == (1 << count) - 1);
    for (int i = 0; i < 4096; i++) CHECK(cow[i] == 0x5a);
    CHECK(munmap(cow, 4096) == 0);
    printf("pread variant=%s workers=%d calls=%d wall-us=%ju system-us=%ju "
        "loop-span-us=%ju overlap-us=%ju\n", indirect ? "indirect" : "direct",
        count, ITERATIONS * count, (uintmax_t)(after.usec - before.usec),
        (uintmax_t)system, (uintmax_t)(last - first),
        (uintmax_t)(overlap_end > overlap_start ? overlap_end - overlap_start : 0));
    printf("fastcalls");
    for (int i = 0; i < cpus; i++) {
        uint64_t fast = before.has_fast ? after.fast[i] - before.fast[i] : 0;
        printf(" %ju", (uintmax_t)fast);
    }
    putchar('\n');
    printf("system-ticks");
    for (int i = 0; i < cpus; i++) {
        CHECK(after.ticks[i][CP_SYS] >= before.ticks[i][CP_SYS]);
        printf(" %lu", after.ticks[i][CP_SYS] - before.ticks[i][CP_SYS]);
    }
    putchar('\n');
    fflush(stdout);
}

int
main(int argc, char **argv)
{
    CHECK(argc == 1);
    int cpus = 0;
    size_t length = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &length, NULL, 0) == 0 &&
        length == sizeof(cpus) && cpus >= 1 && cpus <= MAX_CPUS);
    printf("pread SMP cpus=%d\n", cpus);
    edges(argv[0]);
    for (int count = 1; count <= cpus; count *= 2) {
        run(cpus, count, 0, argv[0]);
        run(cpus, count, 1, argv[0]);
    }
    puts("pread SMP probe passed");
    return 0;
}
