// FreeBSD 15.2 libc scheduling calls on SwiftBSD's single virtual CPU.
#include <sys/types.h>
#include <sys/resource.h>
#include <sys/rtprio.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <time.h>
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

// A lower-ranked RT child stays runnable while its parent yields. Once
// the parent's priority drops the child must get the CPU first.
static int
queue_order(int policy)
{
    int gate[2], done[2], status;
    char result;
    struct sched_param request = { .sched_priority = 15 };
    struct rtprio lower = { RTP_PRIO_REALTIME, 20 };
    CHECK(pipe(gate) == 0 && pipe2(done, O_NONBLOCK) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        close(gate[1]);
        _exit(read(gate[0], &result, 1) != 1 || write(done[1], &result, 1) != 1);
    }
    CHECK(close(gate[0]) == 0 && close(done[1]) == 0);
    CHECK(sched_setscheduler(0, policy, &request) == 0);
    CHECK(rtprio(RTP_SET, child, &lower) == 0);
    struct sched_param observed;
    CHECK(sched_getscheduler(child) == SCHED_RR);
    CHECK(sched_getparam(child, &observed) == 0 && observed.sched_priority == 11);
    CHECK(write(gate[1], "x", 1) == 1);
    for (int i = 0; i < 4; ++i)
        CHECK(sched_yield() == 0);
    CHECK(read(done[0], &result, 1) == -1 && errno == EAGAIN);
    request.sched_priority = 5;
    CHECK(sched_setparam(0, &request) == 0 && sched_getscheduler(0) == policy);
    CHECK(sched_yield() == 0);
    CHECK(read(done[0], &result, 1) == 1 && result == 'x');
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(close(gate[1]) == 0 && close(done[0]) == 0);

    // FreeBSD permits changing the parameter of an inherited policy
    // after dropping privilege. Setting a real-time class still needs root.
    child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(setuid(1001) == 0 && sched_getscheduler(0) == policy);
        request.sched_priority = 21;
        CHECK(sched_setparam(0, &request) == 0);
        CHECK(sched_getparam(0, &request) == 0 && request.sched_priority == 21);
        request.sched_priority = 32;
        CHECK(sched_setparam(getpid(), &request) == -1 && errno == EINVAL);
        request.sched_priority = 1;
        CHECK(sched_setscheduler(0, policy, &request) == -1 && errno == EPERM);
        CHECK(sched_setscheduler(0, SCHED_OTHER, &request) == -1 && errno == EPERM);
        CHECK(rtprio_thread(RTP_SET, 0, &lower) == -1 && errno == EPERM);
        CHECK(rtprio(RTP_SET, 0, &lower) == -1 && errno == EPERM);
        lower.type = RTP_PRIO_NORMAL;
        CHECK(rtprio_thread(RTP_SET, 0, &lower) == 0 && sched_getscheduler(0) == SCHED_OTHER);
        _exit(0);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    return 0;
}

// Successive system calls re-arm the guest timer on each return to
// user mode. Equal-priority RR peers must still share the CPU.
static int
round_robin(void)
{
    int ready[2], status;
    char mark = 0;
    struct timespec start, now;
    struct sched_param request = { .sched_priority = 7 };
    CHECK(pipe2(ready, O_NONBLOCK) == 0);
    CHECK(sched_setscheduler(0, SCHED_RR, &request) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(sched_getscheduler(0) == SCHED_RR);
        _exit(write(ready[1], "r", 1) != 1);
    }
    CHECK(close(ready[1]) == 0);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    while (read(ready[0], &mark, 1) == -1) {
        int error = errno;
        CHECK(error == EAGAIN);
        CHECK(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
        CHECK(now.tv_sec - start.tv_sec < 3);
    }
    CHECK(mark == 'r');
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(close(ready[0]) == 0);
    return 0;
}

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
    if (geteuid() == 0) {
        CHECK(rtprio_thread(RTP_SET, 0, &prio) == 0);
        CHECK(sched_getscheduler(0) == SCHED_FIFO);
        CHECK(sched_getparam(0, &current) == 0 && current.sched_priority == 30);
        CHECK(sched_setscheduler(0, SCHED_OTHER, &requested) == 0);
    } else {
        CHECK(rtprio_thread(RTP_SET, 0, &prio) == -1 && errno == EPERM);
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
        CHECK(sched_setscheduler(0, SCHED_RR, &requested) == 0);
        CHECK(sched_getscheduler(0) == SCHED_RR);
        CHECK(rtprio_thread(RTP_LOOKUP, 0, &prio) == 0);
        CHECK(prio.type == RTP_PRIO_REALTIME && prio.prio == 30);
        CHECK(queue_order(SCHED_RR) == 0);
        CHECK(queue_order(SCHED_FIFO) == 0);
        CHECK(round_robin() == 0);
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
