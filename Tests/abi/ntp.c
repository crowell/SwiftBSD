// Real clock controls are exercised only in the disposable test guests.
#include <sys/types.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/timeffc.h>
#include <sys/timex.h>
#include <sys/wait.h>
#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

_Static_assert(sizeof(struct timex) == 136 && offsetof(struct timex, constant) == 48,
    "FreeBSD LP64 timex");
_Static_assert(sizeof(struct ntptimeval) == 48 && offsetof(struct ntptimeval, time_state) == 40,
    "FreeBSD LP64 ntptimeval");

#define CHECK(expr) do {                                         \
    errno = 0;                                                   \
    if (!(expr)) {                                               \
        fprintf(stderr, "ntp line %d failed (%s), errno %d\n",   \
            __LINE__, #expr, errno);                             \
        goto restore;                                            \
    }                                                            \
} while (0)

int
main(void)
{
    char ident[64];
    size_t size = sizeof(ident);
    const char *stock = getenv("STOCK_FREEBSD_TEST");
    if ((!stock || strcmp(stock, "1") != 0) &&
        (sysctlbyname("kern.ident", ident, &size, NULL, 0) < 0 ||
        size != sizeof("SwiftBSD") || memcmp(ident, "SwiftBSD", size) != 0)) {
        fprintf(stderr, "ntp requires an isolated test guest\n");
        return 1;
    }
    int ok = 0, changed = 0, status;
    struct timex initial = {0}, tx = {0};
    struct ntptimeval sample;
    struct timespec before, after;
    // Both 15.2 GENERIC kernels are built without options FFCLOCK.
    ffcounter count;
    struct ffclock_estimate estimate = {0};
    CHECK(syscall(SYS_ffclock_getcounter, &count) == -1 && errno == ENOSYS);
    CHECK(syscall(SYS_ffclock_getestimate, &estimate) == -1 && errno == ENOSYS);
    CHECK(syscall(SYS_ffclock_setestimate, &estimate) == -1 && errno == ENOSYS);
    CHECK(syscall(SYS_ntp_gettime, NULL) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_ntp_adjtime, NULL) == -1 && errno == EFAULT);

    CHECK(ntp_adjtime(&initial) == TIME_ERROR && (initial.status & STA_UNSYNC));
    CHECK(initial.tolerance == MAXFREQ * SCALE_PPM);
    CHECK(clock_gettime(CLOCK_REALTIME, &before) == 0);
    CHECK(ntp_gettime(&sample) == TIME_ERROR && sample.time_state == TIME_ERROR);
    CHECK(clock_gettime(CLOCK_REALTIME, &after) == 0);
    CHECK(timespeccmp(&sample.time, &before, >=) && timespeccmp(&sample.time, &after, <=));
    CHECK(sample.maxerror >= initial.maxerror && sample.esterror == initial.esterror);
    CHECK(sample.time.tv_nsec >= 0 && sample.time.tv_nsec < NANOSECOND);

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (setuid(1001) != 0 || ntp_adjtime(&tx) != TIME_ERROR ||
            ntp_gettime(&sample) != TIME_ERROR)
            _exit(1);
        tx.modes = MOD_ESTERROR;
        _exit(ntp_adjtime(&tx) != -1 || errno != EPERM);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0);

    tx.modes = MOD_MAXERROR | MOD_ESTERROR | MOD_NANO | MOD_FREQUENCY;
    tx.freq = -65536;
    tx.maxerror = 123456;
    tx.esterror = 654;
    changed = 1;
    CHECK(ntp_adjtime(&tx) == TIME_ERROR && (tx.status & STA_NANO));
    CHECK(tx.freq == -65536 && tx.maxerror == 123456 && tx.esterror == 654);
    CHECK(ntp_gettime(&sample) == TIME_ERROR && sample.esterror == 654);
    CHECK(sample.maxerror >= 123456 && (sample.maxerror - 123456) % (MAXFREQ / 1000) == 0);
    memset(&tx, 0, sizeof(tx));
    CHECK(ntp_adjtime(&tx) == TIME_ERROR && tx.freq == -65536 && tx.esterror == 654);
    tx.modes = MOD_MICRO | MOD_STATUS;
    tx.status = 0;
    CHECK(ntp_adjtime(&tx) == TIME_OK && !(tx.status & (STA_UNSYNC | STA_NANO)));
    CHECK(ntp_gettime(&sample) == TIME_OK && sample.time_state == TIME_OK);
    ok = 1;
restore:
    if (changed) {
        initial.modes = MOD_MAXERROR | MOD_ESTERROR | MOD_FREQUENCY | MOD_STATUS |
            ((initial.status & STA_NANO) ? MOD_NANO : MOD_MICRO);
        if (ntp_adjtime(&initial) != TIME_ERROR)
            return 1;
    }
    if (ok)
        puts("ntp probe passed");
    return !ok;
}
