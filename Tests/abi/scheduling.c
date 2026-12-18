// FreeBSD 15.2 libc scheduling calls on SwiftBSD's single virtual CPU.
#include <sys/types.h>
#include <sys/resource.h>
#include <sys/rtprio.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <errno.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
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
    struct rtprio prio;
    long tid;
    struct sched_param original, current, requested;
    struct timespec quantum;
    pid_t self = getpid();

    CHECK(getrlimit(RLIMIT_NOFILE, &files) == 0 && files.rlim_cur > 3);
    int stock = getenv("STOCK_FREEBSD_TEST") != NULL;
    // FreeBSD also caps descriptor allocation at kern.maxfilesperproc.
    int ceiling = getdtablesize();
    CHECK(ceiling > 3 && ceiling <= files.rlim_cur);
    if (!stock)
        CHECK(ceiling == files.rlim_cur);
    struct rlimit saved = files;
    files.rlim_cur = ceiling - 1;
    CHECK(setrlimit(RLIMIT_NOFILE, &files) == 0);
    CHECK(getdtablesize() == files.rlim_cur);
    CHECK(setrlimit(RLIMIT_NOFILE, &saved) == 0);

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
    // ULE adjusts the timeshare priority dynamically. SwiftBSD retains
    // the requested value and uses it when choosing a syscall budget.
    CHECK(sched_getparam(0, &current) == 0);
    CHECK(stock ? current.sched_priority >= 0 && current.sched_priority <= 167 :
        current.sched_priority == 37);
    CHECK(thr_self(&tid) == 0 && thr_set_name(tid, "sched") == 0);
    CHECK(thr_set_name(0, NULL) == -1 && errno == ESRCH);
    CHECK(thr_set_name(0, (const char *)-1) == -1 && errno == EFAULT);
    CHECK(rtprio_thread(RTP_LOOKUP, tid, &prio) == 0);
    CHECK(prio.type == RTP_PRIO_NORMAL && (stock ? prio.prio <= 167 : prio.prio == 130));
    // rtprio takes a process ID, while rtprio_thread takes a thread ID.
    CHECK(rtprio(RTP_LOOKUP, self, &prio) == 0 && prio.type == RTP_PRIO_NORMAL);
    prio.prio = 130;
    CHECK(rtprio(RTP_SET, self, &prio) == 0);
    CHECK(rtprio(RTP_LOOKUP, 0, &prio) == 0 && prio.type == RTP_PRIO_NORMAL);
    CHECK(stock ? prio.prio <= 167 : prio.prio == 130);
    CHECK(rtprio_thread(RTP_SET, -1, NULL) == -1 && errno == ESRCH);
    CHECK(rtprio_thread(RTP_SET, 0, NULL) == -1 && errno == EFAULT);
    CHECK(rtprio_thread(RTP_LOOKUP, 0, NULL) == -1 && errno == EFAULT);
    CHECK(rtprio_thread(2, tid, &prio) == -1 && errno == EINVAL);
    prio.prio = 168;
    CHECK(rtprio_thread(RTP_SET, tid, &prio) == -1 && errno == EINVAL);
    prio = (struct rtprio){ RTP_PRIO_FIFO, 1 };
    int denied = geteuid() == 0 ? EOPNOTSUPP : EPERM;
    if (stock) {
        CHECK(rtprio_thread(RTP_SET, 0, &prio) == 0);
        CHECK(sched_getscheduler(0) == SCHED_FIFO);
        CHECK(sched_setscheduler(0, SCHED_OTHER, &requested) == 0);
    } else {
        CHECK(rtprio_thread(RTP_SET, 0, &prio) == -1 && errno == denied);
    }
    CHECK(rtprio_thread(RTP_LOOKUP, 0, &prio) == 0 && (stock ? prio.prio <= 167 : prio.prio == 130));
    if (geteuid() == 0) {
        int status;
        pid_t child = fork();
        CHECK(child != -1);
        if (child == 0) {
            CHECK(thr_wake(tid) == -1 && errno == ESRCH);
            CHECK(thr_set_name(tid, "foreign") == -1 && errno == ESRCH);
            CHECK(rtprio_thread(RTP_LOOKUP, tid, &prio) == 0 && (stock ? prio.prio <= 167 : prio.prio == 130));
            CHECK(rtprio_thread(RTP_SET, tid, &prio) == 0);
            CHECK(setuid(1001) == 0);
            CHECK(rtprio_thread(RTP_SET, tid, &prio) == -1 && errno == EPERM);
            CHECK(rtprio(RTP_SET, self, &prio) == -1 && errno == EPERM);
            prio = (struct rtprio){ RTP_PRIO_IDLE, 1 };
            CHECK(rtprio_thread(RTP_SET, 0, &prio) == -1 && errno == EPERM);
            _exit(0);
        }
        CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    requested.sched_priority = -1;
    CHECK(sched_setparam(0, &requested) == -1 && errno == EINVAL);
    requested.sched_priority = 1;
    if (geteuid() == 0) {
        if (stock) {
            CHECK(sched_setscheduler(0, SCHED_RR, &requested) == 0);
            CHECK(sched_getscheduler(0) == SCHED_RR);
        } else {
            CHECK(sched_setscheduler(0, SCHED_RR, &requested) == -1 && errno == EOPNOTSUPP);
            CHECK(sched_getscheduler(0) == SCHED_OTHER);
            CHECK(sched_getparam(self, &current) == 0 && current.sched_priority == 37);
        }
        CHECK(sched_setscheduler(0, SCHED_OTHER, &original) == 0);
    } else {
        CHECK(sched_setscheduler(0, SCHED_OTHER, &original) == -1 && errno == EPERM);
        CHECK(sched_setparam(0, &original) == 0);
    }
    CHECK(sched_getparam(self, &current) == 0);
    CHECK(stock ? current.sched_priority >= 0 && current.sched_priority <= 167 :
        current.sched_priority == original.sched_priority);
    CHECK(sched_rr_get_interval(self, &quantum) == 0);
    CHECK(quantum.tv_sec == 0 && (stock ? quantum.tv_nsec > 0 : quantum.tv_nsec == 10000000));
    CHECK(sched_yield() == 0);
    puts("scheduling probe passed");
    return 0;
}
