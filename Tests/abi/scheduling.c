// FreeBSD 15.2 libc scheduling calls on SwiftBSD's single virtual CPU.
#include <sys/resource.h>
#include <errno.h>
#include <sched.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "scheduling line %d failed (%s), errno %d\n",   \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    struct rlimit files;
    struct sched_param original, current, requested;
    struct timespec quantum;
    pid_t self = getpid();

    CHECK(getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur > 3);
    CHECK(getdtablesize() == files.rlim_cur);
    files.rlim_cur--;
    CHECK(setrlimit(RLIMIT_NOFILE, &files) == 0);
    CHECK(getdtablesize() == files.rlim_cur);
    files.rlim_cur++;
    CHECK(setrlimit(RLIMIT_NOFILE, &files) == 0);

    CHECK(sched_getcpu() == 0);
    CHECK(sched_getscheduler(self) == SCHED_OTHER);
    CHECK(sched_get_priority_min(SCHED_OTHER) == 0);
    CHECK(sched_get_priority_max(SCHED_OTHER) == 167);
    CHECK(sched_get_priority_min(SCHED_FIFO) == 0);
    CHECK(sched_get_priority_max(SCHED_RR) == 31);
    CHECK(sched_get_priority_max(-1) == -1 && errno == EINVAL);
    CHECK(sched_getparam(0, &original) == 0);
    requested.sched_priority = 37;
    CHECK(sched_setparam(self, &requested) == 0);
    CHECK(sched_getparam(0, &current) == 0 && current.sched_priority == 37);
    requested.sched_priority = -1;
    CHECK(sched_setparam(0, &requested) == -1 && errno == EINVAL);
    requested.sched_priority = 1;
    if (geteuid() == 0) {
        CHECK(sched_setscheduler(0, SCHED_RR, &requested) == -1 && errno == EOPNOTSUPP);
        CHECK(sched_getscheduler(0) == SCHED_OTHER);
        CHECK(sched_getparam(self, &current) == 0 && current.sched_priority == 37);
        CHECK(sched_setscheduler(0, SCHED_OTHER, &original) == 0);
    } else {
        CHECK(sched_setscheduler(0, SCHED_OTHER, &original) == -1 && errno == EPERM);
        CHECK(sched_setparam(0, &original) == 0);
    }
    CHECK(sched_getparam(self, &current) == 0 && current.sched_priority == original.sched_priority);
    CHECK(sched_rr_get_interval(self, &quantum) == 0);
    CHECK(quantum.tv_sec == 0 && quantum.tv_nsec == 10000000);
    CHECK(sched_yield() == 0);
    puts("scheduling probe passed");
    return 0;
}
