// Compare process-local and CPU-local FreeBSD syscalls on pinned processes.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "local syscall line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { MAX_CPU = 4, LOOPS = 30000 };
struct interval { int cpu; uint64_t begin, end; };

static uint64_t
microseconds(void)
{
    struct timespec ts;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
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

static void
child(int cpu, int cpus, int mode, int gate, int ready, int report)
{
    if (mode < 4) pin(cpu);
    if (mode < 2 || mode == 4) {
        // FreeBSD's setugid bit is sticky. The pre-existing value can be
        // inherited from login, but this transition must set it to one.
        CHECK(setresuid(0, 2000 + cpu, 0) == 0);
        CHECK(issetugid() == 1 && syscall(SYS_issetugid) == 1);
    } else if (mode < 4) {
        CHECK(sched_getcpu() == cpu && syscall(SYS_sched_getcpu) == cpu);
        if (cpus > 1) {
            pin((cpu + 1) % cpus);
            CHECK(sched_getcpu() == (cpu + 1) % cpus &&
                  syscall(SYS_sched_getcpu) == (cpu + 1) % cpus);
            pin(cpu);
            CHECK(sched_getcpu() == cpu && syscall(SYS_sched_getcpu) == cpu);
        }
    } else {
        int on = sched_getcpu();
        CHECK(on >= 0 && on < cpus);
    }
    char token;
    CHECK(write(ready, "r", 1) == 1);
    CHECK(read(gate, &token, 1) == 0);
    struct interval span = { .cpu = cpu, .begin = microseconds() };
    for (int i = 0; i < LOOPS; ++i) {
        errno = EBUSY;
        long result;
        switch (mode) {
        case 0: result = issetugid(); break;
        case 1: case 4: result = syscall(SYS_issetugid); break;
        case 2: result = sched_getcpu(); break;
        default: result = syscall(SYS_sched_getcpu); break;
        }
        if (mode == 5) CHECK(result >= 0 && result < cpus && errno == EBUSY);
        else CHECK(result == (mode < 2 || mode == 4 ? 1 : cpu) && errno == EBUSY);
    }
    span.end = microseconds();
    CHECK(span.end > span.begin);
    CHECK(write(report, &span, sizeof(span)) == sizeof(span));
    _exit(cpu + 1);
}

static void
run(int cpus, int mode)
{
    int gate[2], ready[2], report[2], status;
    pid_t children[MAX_CPU];
    uint64_t before[MAX_CPU] = {0}, after[MAX_CPU] = {0};
    CHECK(pipe(gate) == 0 && pipe(ready) == 0 && pipe(report) == 0);
    for (int i = 0; i < cpus; ++i) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0 && close(report[0]) == 0);
            child(i, cpus, mode, gate[0], ready[1], report[1]);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0 && close(report[1]) == 0);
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
    unsigned seen = 0;
    for (int i = 0; i < cpus; ++i) {
        struct interval span;
        CHECK(read(report[0], &span, sizeof(span)) == sizeof(span));
        CHECK(span.cpu >= 0 && span.cpu < cpus && !(seen & (1U << span.cpu)));
        seen |= 1U << span.cpu;
        first = span.begin < first ? span.begin : first;
        last = span.end > last ? span.end : last;
        overlap_first = span.begin > overlap_first ? span.begin : overlap_first;
        overlap_last = span.end < overlap_last ? span.end : overlap_last;
    }
    CHECK(seen == (1U << cpus) - 1 && close(report[0]) == 0 && close(ready[0]) == 0);
    CHECK(last > first && (cpus == 1 || overlap_last > overlap_first));
    static const char *names[] = {"sugid-direct", "sugid-indirect", "cpu-direct", "cpu-indirect",
                                  "sugid-unpinned", "cpu-unpinned"};
    printf("local mode=%s workers=%d calls=%d wall-us=%ju overlap-us=%ju\n",
           names[mode], cpus, LOOPS * cpus, (uintmax_t)(last - first),
           (uintmax_t)(overlap_last > overlap_first ? overlap_last - overlap_first : 0));
    if (has_fast) {
        printf("fastcalls");
        for (int i = 0; i < cpus; ++i) {
            CHECK(after[i] >= before[i]);
            printf(" %ju", (uintmax_t)(after[i] - before[i]));
        }
        putchar('\n');
        // Raw syscall(2) must prove the requested operation ran on every
        // AP. A direct libc wrapper may use a user-space fast clock/CPU
        // mechanism, so its behavioral check is separate.
        if (cpus > 1 && mode >= 4)
            for (int i = 1; i < cpus; ++i)
                CHECK(after[i] - before[i] > 1000);
        else if (cpus > 1 && (mode & 1))
            for (int i = 1; i < cpus; ++i)
                CHECK(after[i] - before[i] > LOOPS * 9 / 10);
    }
}

int
main(void)
{
    int cpus;
    size_t length = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &length, NULL, 0) == 0 && length == sizeof(cpus));
    CHECK(cpus == 1 || cpus == 4);
    for (int mode = 0; mode < 4; ++mode) run(cpus, mode);
    if (cpus > 1) for (int mode = 4; mode < 6; ++mode) run(cpus, mode);
    puts("process-local SMP probe passed");
    return 0;
}
