// Only the disposable reference VM opts into clock changes on FreeBSD.
#include <sys/types.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/timerfd.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do {                                             \
    errno = 0;                                                       \
    if (!(expr)) {                                                   \
        fprintf(stderr, "walltime line %d failed (%s), errno %d\n",  \
            __LINE__, #expr, errno);                                 \
        goto restore;                                                \
    }                                                                \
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
        fprintf(stderr, "walltime requires an isolated test guest\n");
        return 1;
    }
    int ok = 0, changed = 0, adjusting = 0, status;
    struct timespec wall, start, now, elapsed;
    struct timeval tv, old, zero = {0, 0}, adjust = {0, 20000};
    CHECK(clock_gettime(CLOCK_REALTIME, &wall) == 0);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    CHECK(clock_settime(CLOCK_MONOTONIC, &wall) == -1 && errno == EINVAL);
    now = (struct timespec){0, 1000000000};
    CHECK(clock_settime(CLOCK_REALTIME, &now) == -1 && errno == EINVAL);
    tv = (struct timeval){0, 1000000};
    CHECK(settimeofday(&tv, NULL) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_settimeofday, NULL, NULL) == 0);
    CHECK(syscall(SYS_settimeofday, NULL, (void *)-1) == -1 && errno == EFAULT);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (setuid(1001) != 0)
            _exit(1);
        if (clock_settime(CLOCK_MONOTONIC, &wall) != -1 || errno != EPERM)
            _exit(2);
        if (settimeofday(&tv, NULL) != -1 || errno != EPERM)
            _exit(3);
        if (adjtime(&zero, NULL) != -1 || errno != EPERM)
            _exit(4);
        _exit(adjtime(NULL, &old) != 0);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0);

    int absolute = timerfd_create(CLOCK_REALTIME, TFD_NONBLOCK);
    int relative = timerfd_create(CLOCK_REALTIME, TFD_NONBLOCK);
    CHECK(absolute >= 0 && relative >= 0);
    struct itimerspec spec = {{0, 0}, {60, 0}};
    CHECK(timerfd_settime(relative, 0, &spec, NULL) == 0);
    spec.it_value.tv_sec += wall.tv_sec;
    CHECK(timerfd_settime(absolute, TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET, &spec, NULL) == 0);
    now = wall;
    now.tv_sec += 120;
    CHECK(clock_settime(CLOCK_REALTIME, &now) == 0);
    changed = 1;
    CHECK(gettimeofday(&tv, NULL) == 0 && tv.tv_sec >= now.tv_sec && tv.tv_sec < now.tv_sec + 5);
    uint64_t value;
    CHECK(read(absolute, &value, sizeof(value)) == -1 && errno == ECANCELED);
    CHECK(timerfd_gettime(relative, &spec) == 0 && spec.it_value.tv_sec > 45);
    CHECK(close(absolute) == 0 && close(relative) == 0);
    tv.tv_sec = wall.tv_sec - 60;
    tv.tv_usec = 123456;
    CHECK(settimeofday(&tv, NULL) == 0);
    CHECK(clock_gettime(CLOCK_REALTIME, &now) == 0 && now.tv_sec >= tv.tv_sec && now.tv_sec < tv.tv_sec + 5);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &now) == 0 && now.tv_sec >= start.tv_sec && now.tv_sec < start.tv_sec + 15);
    CHECK(adjtime(&adjust, NULL) == 0);
    adjusting = 1;
    CHECK(adjtime(NULL, &old) == 0 && old.tv_sec == 0 && old.tv_usec > 0 && old.tv_usec <= 20000);
    ok = 1;
restore:
    if (adjusting && adjtime(&zero, NULL) != 0)
        return 1;
    if (changed) {
        if (clock_gettime(CLOCK_MONOTONIC, &now) != 0)
            return 1;
        timespecsub(&now, &start, &elapsed);
        timespecadd(&wall, &elapsed, &now);
        if (clock_settime(CLOCK_REALTIME, &now) != 0)
            return 1;
    }
    if (ok)
        puts("walltime probe passed");
    return !ok;
}
