// Run unchanged against the FreeBSD 15.2 release libc and kernel.
#include <sys/types.h>
#include <sys/event.h>
#include <sys/select.h>
#include <sys/timerfd.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do {                                               \
    errno = 0;                                                         \
    if (!(expr)) {                                                     \
        fprintf(stderr, "timerfd line %d failed (%s), errno %d\n",     \
            __LINE__, #expr, errno);                                   \
        return 1;                                                      \
    }                                                                  \
} while (0)

int
main(void)
{
    struct itimerspec off = {0}, one = { .it_value.tv_nsec = 20000000 };
    struct itimerspec old, current, spec = { .it_interval.tv_nsec = 1000000000 };
    uint64_t count = 0;
    struct iovec parts[] = { { &count, 3 }, { (char *)&count + 3, 5 } };
    CHECK(timerfd_create(-1, 0) == -1 && errno == EINVAL);
    CHECK(timerfd_create(CLOCK_REALTIME, 1) == -1 && errno == EINVAL);
    CHECK(timerfd_settime(-1, 4, NULL, NULL) == -1 && errno == EFAULT);
    CHECK(timerfd_settime(-1, 4, &off, NULL) == -1 && errno == EINVAL);
    CHECK(timerfd_gettime(-1, &current) == -1 && errno == EBADF);
    int fd = timerfd_create(CLOCK_MONOTONIC, TFD_CLOEXEC | TFD_NONBLOCK);
    CHECK(fd >= 0 && fcntl(fd, F_GETFD) == FD_CLOEXEC);
    CHECK(timerfd_gettime(fd, NULL) == -1 && errno == EFAULT);
    CHECK(timerfd_settime(fd, 0, &spec, NULL) == -1 && errno == EINVAL);
    CHECK(read(fd, &count, 7) == -1 && errno == EINVAL);
    CHECK(read(fd, &count, 8) == -1 && errno == EAGAIN);
    int alias = dup(fd);
    CHECK(alias >= 0 && fcntl(alias, F_GETFD) == 0);
    struct pollfd p = { .fd = alias, .events = POLLIN | POLLOUT };
    CHECK(poll(&p, 1, 0) == 0);
    CHECK(timerfd_settime(fd, 0, &one, &old) == 0);
    CHECK(!timespecisset(&old.it_interval) && !timespecisset(&old.it_value));
    CHECK(poll(&p, 1, 3000) == 1 && p.revents == POLLIN);
    CHECK(readv(alias, parts, 2) == 8 && count == 1);
    CHECK(read(fd, &count, 8) == -1 && errno == EAGAIN);
    CHECK(timerfd_gettime(fd, &current) == 0 && !timespecisset(&current.it_value));

    // Rearming clears pending expirations. select must wake at the
    // descriptor's deadline, before its own timeout.
    fd_set set;
    FD_ZERO(&set);
    FD_SET(fd, &set);
    struct timeval timeout = { .tv_sec = 3 };
    spec.it_value = spec.it_interval = one.it_value;
    CHECK(timerfd_settime(alias, 0, &spec, NULL) == 0);
    CHECK(select(fd + 1, &set, NULL, NULL, &timeout) == 1 && FD_ISSET(fd, &set));
    CHECK(usleep(60000) == 0);
    CHECK(read(fd, &count, 8) == 8 && count >= 3);
    CHECK(poll(&p, 1, 3000) == 1);
    CHECK(timerfd_settime(alias, 0, &off, &old) == 0 && old.it_interval.tv_nsec == 20000000);
    CHECK(poll(&p, 1, 0) == 0);
    int q = kqueue();
    struct kevent change, event;
    struct timespec limit = { .tv_sec = 3 };
    CHECK(q >= 0);
    EV_SET(&change, fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
    CHECK(timerfd_settime(fd, 0, &one, NULL) == 0);
    CHECK(kevent(q, &change, 1, &event, 1, &limit) == 1);
    CHECK(event.filter == EVFILT_READ && !(event.flags & EV_ERROR) && event.data == 1);
    CHECK(close(q) == 0 && close(fd) == 0 && close(alias) == 0);

    // Validate initialized inputs on a closed descriptor. A failed
    // gettime does not initialize its output. Invalid times take priority
    // over EBADF, but valid times on the same descriptor must yield EBADF.
    struct itimerspec closed = {
        .it_interval = { 0x7ffda48, 0x7ffdac8 },
        .it_value = { 0x2024740, 0x2024740 }
    };
    CHECK(timerfd_gettime(fd, &closed) == -1 && errno == EBADF);
    CHECK(timerfd_settime(fd, 0, &closed, NULL) == -1 && errno == EBADF);
    closed.it_interval.tv_nsec = 1000000000;
    CHECK(timerfd_settime(fd, 0, &closed, NULL) == -1 && errno == EINVAL);
    closed.it_interval.tv_nsec = 0;
    closed.it_value.tv_sec = -1;
    CHECK(timerfd_settime(fd, 0, &closed, NULL) == -1 && errno == EINVAL);

    // Absolute realtime in the past counts missed periods in one read.
    fd = timerfd_create(CLOCK_REALTIME, 0);
    CHECK(fd >= 0);
    spec = (struct itimerspec){ .it_interval.tv_sec = 1 };
    CHECK(clock_gettime(CLOCK_REALTIME, &spec.it_value) == 0);
    spec.it_value.tv_sec -= 2;
    CHECK(timerfd_settime(fd, TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET, &spec, NULL) == 0);
    CHECK(read(fd, &count, 8) == 8 && count >= 3);
    CHECK(close(fd) == 0);

    // A forked writer can arm the same description while a read sleeps.
    fd = timerfd_create(CLOCK_UPTIME, 0);
    CHECK(fd >= 0);
    int status;
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(usleep(30000) == 0);
        CHECK(timerfd_settime(fd, 0, &one, NULL) == 0 && close(fd) == 0);
        _exit(0);
    }
    CHECK(read(fd, &count, 8) == 8 && count == 1);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(close(fd) == 0);
    puts("timerfd probe passed");
    return 0;
}
