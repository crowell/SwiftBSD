// FreeBSD 15.2 GENERIC omits FFCLOCK. The opt-in test image runs the
// same binary with an explicit argument to require functional estimates.
#include <sys/types.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/timeffc.h>
#include <sys/wait.h>
#include <errno.h>
#include <inttypes.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

_Static_assert(sizeof(ffcounter) == 8 && sizeof(struct ffclock_estimate) == 56 &&
    offsetof(struct ffclock_estimate, update_ffcount) == 16 &&
    offsetof(struct ffclock_estimate, period) == 32 &&
    offsetof(struct ffclock_estimate, status) == 48 &&
    offsetof(struct ffclock_estimate, leapsec) == 54, "FreeBSD LP64 ffclock ABI");

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "ffclock line %d: %s, errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)
#define COUNT(p) syscall(SYS_ffclock_getcounter, (p))
#define READ(p) syscall(SYS_ffclock_getestimate, (p))
#define SET(p) syscall(SYS_ffclock_setestimate, (p))

static int
disabled(void)
{
    ffcounter t;
    struct ffclock_estimate estimate = {0};
    CHECK(COUNT(&t) == -1 && errno == ENOSYS);
    CHECK(READ(&estimate) == -1 && errno == ENOSYS);
    CHECK(SET(&estimate) == -1 && errno == ENOSYS);
    return 0;
}

static int
enabled(void)
{
    struct ffclock_estimate initial, next, actual;
    struct timespec before, begin, end, after, nap = {0, 20000000};
    ffcounter first, last;
    char ident[64];
    size_t size = sizeof(ident);
    int feature = 0, version = 0, status;
    CHECK(sysctlbyname("kern.ident", ident, &size, NULL, 0) == 0 && !strcmp(ident, "SwiftBSD"));
    size = sizeof(feature);
    CHECK(sysctlbyname("kern.features.ffclock", &feature, &size, NULL, 0) == 0 && feature == 1);
    size = sizeof(version);
    CHECK(sysctlbyname("kern.sysclock.ffclock.version", &version, &size, NULL, 0) == 0 && version == 2);
    CHECK(COUNT(NULL) == -1 && errno == EFAULT);
    CHECK(READ(NULL) == -1 && errno == EFAULT);
    CHECK(READ(&initial) == 0 && initial.period > 0 && initial.status == 1);
    CHECK(initial.leapsec == 0 && initial.leapsec_total == 0);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &before) == 0);
    CHECK(COUNT(&first) == 0 && first >= initial.update_ffcount);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &begin) == 0);
    CHECK(nanosleep(&nap, NULL) == 0);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &end) == 0);
    CHECK(COUNT(&last) == 0 && last > first);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &after) == 0);
    // Convert a raw counter interval with the Q0.64 nominal period.
    uint64_t us = (uint64_t)(((__uint128_t)(last - first) * initial.period * 1000000) >> 64);
    int64_t elapsed = (after.tv_sec - before.tv_sec) * 1000000 +
        (after.tv_nsec - before.tv_nsec) / 1000;
    int64_t inner = (end.tv_sec - begin.tv_sec) * 1000000 +
        (end.tv_nsec - begin.tv_nsec) / 1000;
    // Bound both counter reads with monotonic samples so a preemption
    // between calls cannot look like a frequency error.
    CHECK(inner >= 19000 && (int64_t)us >= inner - 2 && (int64_t)us <= elapsed + 2);
    CHECK(clock_gettime(CLOCK_REALTIME, &before) == 0);
    CHECK(COUNT(&last) == 0);
    CHECK(clock_gettime(CLOCK_REALTIME, &after) == 0);
    struct bintime predicted = initial.update_time;
    __uint128_t delta = (__uint128_t)(last - initial.update_ffcount) * initial.period;
    predicted.sec += delta >> 64;
    bintime_addx(&predicted, (uint64_t)delta);
    CHECK(predicted.sec >= before.tv_sec - 1 && predicted.sec <= after.tv_sec + 1);
    printf("ffclock interval %" PRIu64 " us, estimated rate %" PRIu64 " Hz\n",
        us, UINT64_MAX / initial.period);

    // All fields, including signed leap information, survive a kernel copy.
    // The guest continues to use the independent feedback wall clock.
    memset(&next, 0, sizeof(next));
    next.update_time = predicted;
    next.update_time.sec += 3600;
    next.update_ffcount = last;
    next.leapsec_next = last + 100000000;
    next.period = initial.period + 1;
    next.errb_abs = 1234;
    next.errb_rate = 5678;
    next.status = 2;
    next.leapsec_total = -7;
    next.leapsec = -1;
    CHECK(SET(&next) == 0);
    CHECK(SET(NULL) == -1 && errno == EFAULT);
    CHECK(READ(&actual) == 0 && !memcmp(&actual, &next, sizeof(next)));

    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        // Publish from a child, then drop privileges. Permission checking
        // precedes copyin, so even a bad pointer must return EPERM.
        next.errb_abs++;
        if (SET(&next) || setuid(1001)) _exit(2);
        if (SET(NULL) != -1 || errno != EPERM || SET(&initial) != -1 || errno != EPERM) _exit(3);
        if (READ(&actual) || memcmp(&actual, &next, sizeof(next)) || COUNT(&last)) _exit(4);
        _exit(0);
    }
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    next.errb_abs++;
    CHECK(READ(&actual) == 0 && !memcmp(&actual, &next, sizeof(next)));
    // A userland estimate cannot step the default feedback clock.
    CHECK(clock_gettime(CLOCK_REALTIME, &after) == 0 && after.tv_sec >= before.tv_sec);
    CHECK(after.tv_sec < next.update_time.sec);
    CHECK(SET(&initial) == 0);
    CHECK(READ(&actual) == 0 && !memcmp(&actual, &initial, sizeof(initial)));
    puts("ffclock calibration and shared estimate passed");
    return 0;
}

int
main(int argc, char **argv)
{
    if (argc == 1) CHECK(disabled() == 0);
    else CHECK(argc == 2 && !strcmp(argv[1], "enabled") && enabled() == 0);
    puts("ffclock probe passed");
    return 0;
}
