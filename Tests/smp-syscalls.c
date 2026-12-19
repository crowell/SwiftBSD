// Measure actual syscall execution on independent FreeBSD processes. The
// parent starts workers behind a pipe gate and samples per-core CPU states
// before and after their direct getpid/getppid syscalls.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "SMP syscall failure at line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { ITERATIONS = 60000 };
static int cpus, core_mib[2], total_mib[2];

struct sample {
    unsigned long core[4][CPUSTATES];
    unsigned long total[CPUSTATES];
    uint64_t usec;
};

static void
sample(struct sample *s)
{
    struct timespec ts;
    size_t len = sizeof(s->core[0]) * cpus;
    size_t want = len;
    CHECK(sysctl(core_mib, 2, s->core, &len, NULL, 0) == 0 && len == want);
    len = sizeof(s->total);
    CHECK(sysctl(total_mib, 2, s->total, &len, NULL, 0) == 0 && len == sizeof(s->total));
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    s->usec = ts.tv_sec * 1000000ULL + ts.tv_nsec / 1000;
}

static void
worker(int id, int gate, int ready, pid_t parent)
{
    cpuset_t set, got;
    char token;
    CPU_ZERO(&set);
    CPU_SET(id, &set);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(set), &set) == 0);
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(got), &got) == 0);
    CHECK(CPU_CMP(&set, &got) == 0);
    CHECK(write(ready, "r", 1) == 1);
    CHECK(read(gate, &token, 1) == 0);
    pid_t self = getpid();
    for (int i = 0; i < ITERATIONS; i++) {
        CHECK(syscall(SYS_getpid) == self);
        CHECK(syscall(SYS_getppid) == parent);
    }
    _exit(id + 1);
}

static void
run(int count)
{
    int gate[2], ready[2], status;
    pid_t children[4], parent = getpid();
    struct sample a, b;
    uint64_t system = 0;
    char token;
    CHECK(pipe(gate) == 0 && pipe(ready) == 0);
    for (int i = 0; i < count; i++) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0);
            worker(i, gate[0], ready[1], parent);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0);
    for (int i = 0; i < count; i++) CHECK(read(ready[0], &token, 1) == 1);
    CHECK(close(ready[0]) == 0);
    sample(&a);
    CHECK(close(gate[1]) == 0);
    for (int i = 0; i < count; i++) {
        struct rusage ru;
        CHECK(wait4(children[i], &status, 0, &ru) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == i + 1);
        system += ru.ru_stime.tv_sec * 1000000ULL + ru.ru_stime.tv_usec;
    }
    sample(&b);
    CHECK(b.usec > a.usec);
    printf("syscall SMP workers=%d calls=%d wall-us=%ju system-us=%ju\n",
        count, 2 * ITERATIONS * count, (uintmax_t)(b.usec - a.usec), (uintmax_t)system);
    for (int i = 0; i <= cpus; i++) {
        unsigned long *before = i == cpus ? a.total : a.core[i];
        unsigned long *after = i == cpus ? b.total : b.core[i];
        printf("ticks %d", i);
        for (int j = 0; j < CPUSTATES; j++) {
            CHECK(after[j] >= before[j]);
            printf(" %lu", after[j] - before[j]);
        }
        putchar('\n');
    }
}

int
main(void)
{
    size_t len = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &len, NULL, 0) == 0 && len == sizeof(cpus));
    CHECK(cpus == 1 || cpus == 2 || cpus == 4);
    len = 2;
    CHECK(sysctlnametomib("kern.cp_times", core_mib, &len) == 0 && len == 2);
    len = 2;
    CHECK(sysctlnametomib("kern.cp_time", total_mib, &len) == 0 && len == 2);
    printf("syscall SMP cpus=%d\n", cpus);
    run(1);
    if (cpus >= 2) run(2);
    if (cpus >= 4) run(4);
    puts("syscall SMP probe passed");
    return 0;
}
