// Compare realtime syscall behavior and concurrent execution with FreeBSD.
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
#include <sys/time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "wallclock syscall line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { MAX_CPU = 4, LOOPS = 20000 };
struct interval { int cpu; uint64_t begin, end, first_wall, last_wall; };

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
fastcalls(uint64_t values[MAX_CPU], int cpus)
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
edge_cases(void)
{
    struct timeval tv;
    struct timespec ts;
    CHECK(syscall(SYS_gettimeofday, &tv, NULL) == 0);
    CHECK(syscall(SYS_clock_gettime, CLOCK_REALTIME, &ts) == 0);
    CHECK(tv.tv_sec <= ts.tv_sec && ts.tv_sec <= tv.tv_sec + 1);
    CHECK(syscall(SYS_gettimeofday, (void *)1, NULL) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_clock_gettime, CLOCK_REALTIME, (void *)1) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_clock_gettime, -1, &ts) == -1 && errno == EINVAL);
    // A second output pointer exercises the ordinary gettimeofday path.
    struct timezone tz;
    CHECK(syscall(SYS_gettimeofday, &tv, &tz) == 0);
    CHECK(tv.tv_sec > 0 && tz.tz_minuteswest == 0 && tz.tz_dsttime == 0);
}

static void
child(int cpu, int mode, int gate, int ready, int report)
{
    if (mode < 4) pin(cpu);
    edge_cases();
    char token;
    CHECK(write(ready, "r", 1) == 1);
    CHECK(read(gate, &token, 1) == 0);
    struct interval span = { .cpu = cpu, .begin = microseconds() };
    uint64_t previous = 0;
    for (int i = 0; i < LOOPS; ++i) {
        errno = EBUSY;
        uint64_t instant;
        if (mode == 0 || mode == 3 || mode == 4) {
            struct timeval tv;
            CHECK((mode == 3 ? gettimeofday(&tv, NULL) : syscall(SYS_gettimeofday, &tv, NULL)) == 0);
            CHECK(tv.tv_usec >= 0 && tv.tv_usec < 1000000);
            instant = (uint64_t)tv.tv_sec * 1000000 + tv.tv_usec;
        } else {
            struct timespec ts;
            clockid_t id = mode == 2 ? CLOCK_SECOND : CLOCK_REALTIME;
            CHECK(syscall(SYS_clock_gettime, id, &ts) == 0);
            CHECK(ts.tv_nsec >= 0 && ts.tv_nsec < 1000000000);
            if (mode == 2) CHECK(ts.tv_nsec == 0);
            instant = (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
        }
        CHECK(instant >= previous && errno == EBUSY);
        if (i == 0) span.first_wall = instant;
        span.last_wall = instant;
        previous = instant;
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
    struct timeval wall_before, wall_after;
    CHECK(pipe(gate) == 0 && pipe(ready) == 0 && pipe(report) == 0);
    for (int i = 0; i < cpus; ++i) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0 && close(report[0]) == 0);
            child(i, mode, gate[0], ready[1], report[1]);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0 && close(report[1]) == 0);
    char token;
    for (int i = 0; i < cpus; ++i) CHECK(read(ready[0], &token, 1) == 1);
    int has_fast = fastcalls(before, cpus);
    CHECK(gettimeofday(&wall_before, NULL) == 0);
    CHECK(close(gate[1]) == 0);
    for (int i = 0; i < cpus; ++i) {
        CHECK(waitpid(children[i], &status, 0) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == i + 1);
    }
    CHECK(gettimeofday(&wall_after, NULL) == 0);
    CHECK(fastcalls(after, cpus) == has_fast);
    uint64_t lower = (uint64_t)wall_before.tv_sec * 1000000 + wall_before.tv_usec;
    uint64_t upper = (uint64_t)wall_after.tv_sec * 1000000 + wall_after.tv_usec;
    uint64_t first = UINT64_MAX, last = 0, overlap_first = 0, overlap_last = UINT64_MAX;
    unsigned seen = 0;
    for (int i = 0; i < cpus; ++i) {
        struct interval span;
        CHECK(read(report[0], &span, sizeof(span)) == sizeof(span));
        CHECK(span.cpu >= 0 && span.cpu < cpus && !(seen & (1U << span.cpu)));
        CHECK(span.first_wall + 2000000 >= lower && span.last_wall <= upper + 2000000);
        seen |= 1U << span.cpu;
        if (span.begin < first) first = span.begin;
        if (span.end > last) last = span.end;
        if (span.begin > overlap_first) overlap_first = span.begin;
        if (span.end < overlap_last) overlap_last = span.end;
    }
    CHECK(seen == (1U << cpus) - 1 && close(report[0]) == 0 && close(ready[0]) == 0);
    CHECK(cpus == 1 || overlap_last > overlap_first);
    static const char *names[] = {"gettimeofday-raw", "realtime-raw", "second-raw",
                                  "gettimeofday-libc", "gettimeofday-unpinned", "realtime-unpinned"};
    printf("wallclock mode=%s workers=%d calls=%d wall-us=%ju overlap-us=%ju\n", names[mode],
           cpus, LOOPS * cpus, (uintmax_t)(last - first),
           (uintmax_t)(overlap_last > overlap_first ? overlap_last - overlap_first : 0));
    if (has_fast) {
        printf("fastcalls");
        for (int i = 0; i < cpus; ++i) {
            CHECK(after[i] >= before[i]);
            printf(" %ju", (uintmax_t)(after[i] - before[i]));
        }
        putchar('\n');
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
    puts("wallclock SMP probe passed");
    return 0;
}
