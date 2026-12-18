// Exercise FreeBSD's two indirect entry points and process-local state.
#include <sys/types.h>
#include <sys/event.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/syscall.h>
#include <sys/thr.h>
#include <sys/time.h>
#include <sys/uuid.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "dispatch line %d (%s) errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)

static int
waiting(void)
{
    const struct timespec delay = {0, 20000000};
    struct timespec wall0, wall1, cpu0, cpu1, elapsed, charged;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &wall0) == 0);
    CHECK(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpu0) == 0);
    CHECK(nanosleep(&delay, NULL) == 0);
    CHECK(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &cpu1) == 0);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &wall1) == 0);
    timespecsub(&wall1, &wall0, &elapsed);
    timespecsub(&cpu1, &cpu0, &charged);
    CHECK(timespeccmp(&elapsed, &delay, >=));
    CHECK(charged.tv_sec >= 0 && timespeccmp(&charged, &elapsed, <));
    return 0;
}

int
main(void)
{
    char name[64];
    struct uuid ids[3];
    struct timespec zero = {0}, invalid = {0, 1000000000};
    pid_t pid = getpid();
    int status;
    CHECK(syscall(SYS_getpid) == pid && __syscall(SYS_getpid) == pid);
    CHECK(syscall(SYS_sched_getcpu) == 0 && syscall(SYS_yield) == 0);
    CHECK(getpgid(pid) == getpgrp());
    CHECK(setpriority(PRIO_PROCESS, 0, 5) == 0);
    CHECK(getpriority(PRIO_PROCESS, pid) == 5);
    CHECK(setloginclass("swiftbsd") == 0);
    CHECK(getloginclass(name, sizeof(name)) == 0 && strcmp(name, "swiftbsd") == 0);
    CHECK(uuidgen(ids, 3) == 0 && memcmp(ids, ids + 1, sizeof(ids[0])) != 0);
    CHECK(uuidgen(ids, 0) == -1 && errno == EINVAL);
    CHECK(clock_nanosleep(CLOCK_MONOTONIC, 0, &zero, NULL) == 0);
    CHECK(clock_nanosleep(CLOCK_MONOTONIC, 0, &invalid, NULL) == EINVAL);
    CHECK(nanosleep(&zero, NULL) == 0);
    CHECK(nanosleep(&invalid, NULL) == -1 && errno == EINVAL);
    CHECK(waiting() == 0);
    long tid;
    CHECK(thr_self(&tid) == 0 && thr_wake(tid) == 0 && thr_wake(tid) == 0);
    // Wakes coalesce. An invalid timeout leaves the pending wake intact.
    CHECK(thr_suspend(&invalid) == -1 && errno == EINVAL);
    CHECK(thr_suspend(&zero) == 0);
    CHECK(thr_suspend(&zero) == -1 && errno == ETIMEDOUT);

    int queue = kqueuex(KQUEUE_CLOEXEC);
    CHECK(queue >= 0 && fcntl(queue, F_GETFD) == FD_CLOEXEC);
    int fds[2];
    CHECK(pipe(fds) == 0);
    struct pollfd event = {.fd = fds[0], .events = POLLIN};
    CHECK(ppoll(&event, 1, &zero, NULL) == 0);
    CHECK(write(fds[1], "a", 1) == 1);
    CHECK(ppoll(&event, 1, &zero, NULL) == 1 && (event.revents & POLLIN));
    fd_set set;
    FD_ZERO(&set);
    FD_SET(fds[0], &set);
    CHECK(pselect(fds[0] + 1, &set, NULL, NULL, &zero, NULL) == 1 && FD_ISSET(fds[0], &set));
    CHECK(close_range(fds[0], fds[1], 0) == 0);
    CHECK(fcntl(fds[1], F_GETFD) == -1 && errno == EBADF && close(queue) == 0);

    pid_t child = vfork();
    if (child == 0)
        _exit(42);
    CHECK(child > 0 && waitpid(child, &status, 0) == child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 42);
    puts("dispatch probe passed");
    return 0;
}
