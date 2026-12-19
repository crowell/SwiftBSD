// Exercise FreeBSD thr_self copyout from independent CPUs and shared VMs.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <pthread.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "thr_self probe line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { LOOPS = 30000, MAX_CPU = 4 };

struct result { int cpu; long tid; uint64_t begin, end; };

static uint64_t
microseconds(void)
{
    struct timespec now;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    return (uint64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static int
read_fast(uint64_t values[MAX_CPU], int cpus)
{
    size_t size = sizeof(uint64_t) * MAX_CPU;
    int rc = sysctlbyname("kern.swiftbsd.smp_fastcalls", values, &size, NULL, 0);
    if (rc == -1) { CHECK(errno == ENOENT); return 0; }
    CHECK(size == sizeof(uint64_t) * (size_t)cpus);
    return 1;
}

static void *
thread_tid(void *output)
{
    CHECK(thr_self(output) == 0);
    return NULL;
}

static void
test_threaded(void)
{
    pthread_t thread;
    long a = -1, b = -1;
    CHECK(pthread_create(&thread, NULL, thread_tid, &a) == 0);
    CHECK(thr_self(&b) == 0);
    CHECK(pthread_join(thread, NULL) == 0);
    CHECK(a > 0 && b > 0 && a != b);
    puts("threaded TIDs verified");
}

static void
child(int cpu, int mode, int gate, int ready, int report, char *cow, char *shared)
{
    cpuset_t set, got;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(set), &set) == 0);
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(got), &got) == 0);
    CHECK(CPU_CMP(&set, &got) == 0);

    long expected = -1, actual = -1;
    CHECK(thr_self(&expected) == 0 && expected > 0);
    CHECK(syscall(SYS_thr_self, &actual) == 0 && actual == expected);
    errno = 0;
    CHECK(syscall(SYS_thr_self, (long *)(uintptr_t)1) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_thr_self, (long *)cow) == 0);
    memcpy(&actual, cow, sizeof(actual));
    CHECK(actual == expected);
    CHECK(syscall(SYS_thr_self, (long *)(shared + cpu * 4096)) == 0);
    memcpy(&actual, shared + cpu * 4096, sizeof(actual));
    CHECK(actual == expected);

    char *cross = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(cross != MAP_FAILED);
    memset(cross, 0x5a, 8192);
    CHECK(syscall(SYS_thr_self, (long *)(cross + 4096 - 4)) == 0);
    memcpy(&actual, cross + 4096 - 4, sizeof(actual));
    CHECK(actual == expected);
    CHECK(munmap(cross, 8192) == 0);

    char token;
    CHECK(write(ready, "r", 1) == 1);
    CHECK(read(gate, &token, 1) == 0);
    struct result result = { .cpu = cpu, .tid = expected, .begin = microseconds() };
    for (int i = 0; i < LOOPS; ++i) {
        actual = -1;
        errno = EBUSY;
        int rc = mode == 0 ? thr_self(&actual) : (int)syscall(SYS_thr_self, &actual);
        CHECK(rc == 0 && actual == expected && errno == EBUSY);
    }
    result.end = microseconds();
    CHECK(result.end > result.begin);
    CHECK(write(report, &result, sizeof(result)) == sizeof(result));
    _exit(cpu + 1);
}

static void
run(int cpus, int mode)
{
    int gate[2], ready[2], reports[2], status;
    pid_t children[MAX_CPU];
    struct result records[MAX_CPU];
    uint64_t before[MAX_CPU] = {0}, after[MAX_CPU] = {0};
    char *cow = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(cow != MAP_FAILED);
    memset(cow, 0x5a, 4096);
    char path[] = "/tmp/thrself.XXXXXX";
    int file = mkstemp(path);
    CHECK(file >= 0 && unlink(path) == 0 && ftruncate(file, MAX_CPU * 4096) == 0);
    char *shared = mmap(NULL, MAX_CPU * 4096, PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
    CHECK(shared != MAP_FAILED);
    memset(shared, 0, MAX_CPU * 4096);
    CHECK(pipe(gate) == 0 && pipe(ready) == 0 && pipe(reports) == 0);
    for (int i = 0; i < cpus; ++i) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0 && close(reports[0]) == 0);
            child(i, mode, gate[0], ready[1], reports[1], cow, shared);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0 && close(reports[1]) == 0);
    char token;
    for (int i = 0; i < cpus; ++i) CHECK(read(ready[0], &token, 1) == 1);
    int has_fast = read_fast(before, cpus);
    CHECK(close(gate[1]) == 0);
    for (int i = 0; i < cpus; ++i) {
        CHECK(waitpid(children[i], &status, 0) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == i + 1);
    }
    CHECK(read_fast(after, cpus) == has_fast);
    uint64_t first = UINT64_MAX, last = 0, overlap_first = 0, overlap_last = UINT64_MAX;
    for (int i = 0; i < cpus; ++i) {
        struct result r;
        CHECK(read(reports[0], &r, sizeof(r)) == sizeof(r));
        CHECK(r.cpu >= 0 && r.cpu < cpus && r.tid > 0);
        records[r.cpu] = r;
        first = r.begin < first ? r.begin : first;
        last = r.end > last ? r.end : last;
        overlap_first = r.begin > overlap_first ? r.begin : overlap_first;
        overlap_last = r.end < overlap_last ? r.end : overlap_last;
    }
    for (int i = 0; i < cpus; ++i) {
        long observed;
        memcpy(&observed, shared + i * 4096, sizeof(observed));
        CHECK(observed == records[i].tid);
        for (int j = i + 1; j < cpus; ++j) CHECK(records[i].tid != records[j].tid);
    }
    for (int i = 0; i < 8; ++i) CHECK(cow[i] == (char)0x5a);
    CHECK(close(reports[0]) == 0 && close(ready[0]) == 0);
    CHECK(munmap(cow, 4096) == 0 && munmap(shared, MAX_CPU * 4096) == 0);
    CHECK(close(file) == 0);
    printf("thr-self mode=%s workers=%d calls=%d wall-us=%ju overlap-us=%ju\n",
        mode ? "indirect" : "direct", cpus, LOOPS * cpus,
        (uintmax_t)(last - first),
        (uintmax_t)(overlap_last > overlap_first ? overlap_last - overlap_first : 0));
    if (has_fast) {
        printf("fastcalls");
        for (int i = 0; i < cpus; ++i) {
            CHECK(after[i] >= before[i]);
            printf(" %ju", (uintmax_t)(after[i] - before[i]));
        }
        putchar('\n');
        if (cpus > 1) for (int i = 1; i < cpus; ++i) CHECK(after[i] > before[i]);
    }
}

int
main(void)
{
    int cpus;
    size_t size = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &size, NULL, 0) == 0 && size == sizeof(cpus));
    CHECK(cpus == 1 || cpus == 4);
    test_threaded();
    run(cpus, 0);
    run(cpus, 1);
    puts("thr_self SMP probe passed");
    return 0;
}
