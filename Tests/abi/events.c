// Exercise FreeBSD __specialfd through libc. One shared eventfd description
// must wake its readers across dup, fork, poll and kqueue.
#include <sys/event.h>
#include <sys/eventfd.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do {                                                 \
    errno = 0;                                                           \
    if (!(expr)) {                                                       \
        fprintf(stderr, "events line %d failed (%s), errno %d\n",         \
            __LINE__, #expr, errno);                                     \
        return 1;                                                        \
    }                                                                    \
} while (0)

int
main(void)
{
    CHECK(eventfd(0, 2) == -1 && errno == EINVAL);
    int fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
    CHECK(fd >= 0);
    struct stat st;
    CHECK(fstat(fd, &st) == 0 && S_ISFIFO(st.st_mode));
    CHECK((fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0);
    struct pollfd p = { .fd = fd, .events = POLLIN | POLLOUT };
    CHECK(poll(&p, 1, 0) == 1 && p.revents == POLLOUT);
    eventfd_t value;
    CHECK(eventfd_read(fd, &value) == -1 && errno == EAGAIN);
    CHECK(read(fd, &value, 7) == -1 && errno == EINVAL);
    CHECK(eventfd_write(fd, UINT64_MAX) == -1 && errno == EINVAL);
    CHECK(eventfd_write(fd, UINT64_MAX - 1) == 0);
    CHECK(poll(&p, 1, 0) == 1 && p.revents == POLLIN);
    CHECK(eventfd_write(fd, 1) == -1 && errno == EAGAIN);
    CHECK(eventfd_read(fd, &value) == 0 && value == UINT64_MAX - 1);
    int alias = dup(fd);
    CHECK(alias >= 0 && eventfd_write(alias, 4) == 0);
    CHECK(close(alias) == 0);
    value = 9;
    struct iovec vec[2] = { { &value, 2 }, { (char *)&value + 2, 6 } };
    CHECK(writev(fd, vec, 2) == 8);
    int q = kqueue();
    struct kevent k;
    struct timespec zero = { 0 };
    CHECK(q >= 0);
    EV_SET(&k, fd, EVFILT_READ, EV_ADD, 0, 0, NULL);
    CHECK(kevent(q, &k, 1, &k, 1, &zero) == 1 && k.data == 13);
    CHECK(readv(fd, vec, 2) == 8 && value == 13);
    CHECK(kevent(q, NULL, 0, &k, 1, &zero) == 0);
    CHECK(close(q) == 0 && close(fd) == 0);
    fd = eventfd(2, EFD_SEMAPHORE);
    CHECK(fd >= 0 && eventfd_read(fd, &value) == 0 && value == 1);
    CHECK(eventfd_read(fd, &value) == 0 && value == 1);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0)
        _exit(eventfd_write(fd, 1) == 0 ? 0 : 1);
    CHECK(eventfd_read(fd, &value) == 0 && value == 1);
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(close(fd) == 0);
    puts("events probe passed");
    return 0;
}
