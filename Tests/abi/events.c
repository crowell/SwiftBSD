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
#include <signal.h>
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

// Observe postings before ignored signals are discarded or blocked
// standard signals coalesce. The signal mask and handler are independent.
static int
signal_events(void)
{
    int q = kqueue(), status;
    struct kevent k;
    struct timespec zero = {0}, timeout = {3, 0};
    struct pollfd ready = {.fd = q, .events = POLLIN};
    CHECK(q >= 0);
    CHECK(signal(SIGUSR1, SIG_IGN) != SIG_ERR);
    EV_SET(&k, SIGUSR1, EVFILT_SIGNAL, EV_ADD, 0, 99, &ready);
    CHECK(kevent(q, &k, 1, NULL, 0, NULL) == 0);
    CHECK(kevent(q, NULL, 0, &k, 1, &zero) == 0);
    CHECK(kill(getpid(), SIGUSR1) == 0 && kill(getpid(), SIGUSR1) == 0);
    CHECK(poll(&ready, 1, 0) == 1 && (ready.revents & POLLIN));
    CHECK(kevent(q, NULL, 0, &k, 1, &zero) == 1);
    CHECK(k.ident == SIGUSR1 && k.filter == EVFILT_SIGNAL && k.data == 2 && k.udata == &ready);
    CHECK(k.flags == EV_CLEAR && poll(&ready, 1, 0) == 0);
    EV_SET(&k, SIGUSR1, EVFILT_SIGNAL, EV_DISABLE, 0, 0, NULL);
    CHECK(kevent(q, &k, 1, NULL, 0, NULL) == 0);
    CHECK(kill(getpid(), SIGUSR1) == 0 && kevent(q, NULL, 0, &k, 1, &zero) == 0);
    EV_SET(&k, SIGUSR1, EVFILT_SIGNAL, EV_ENABLE, 0, 0, NULL);
    CHECK(kevent(q, &k, 1, &k, 1, &zero) == 1 && k.data == 1);

    sigset_t set, old;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR2);
    CHECK(sigprocmask(SIG_BLOCK, &set, &old) == 0);
    EV_SET(&k, SIGUSR2, EVFILT_SIGNAL, EV_ADD | EV_ONESHOT, 0, 0, NULL);
    CHECK(kevent(q, &k, 1, NULL, 0, NULL) == 0);
    CHECK(kill(getpid(), SIGUSR2) == 0 && kill(getpid(), SIGUSR2) == 0);
    CHECK(kevent(q, NULL, 0, &k, 1, &zero) == 1 && k.ident == SIGUSR2 && k.data == 2);
    CHECK(kill(getpid(), SIGUSR2) == 0 && kevent(q, NULL, 0, &k, 1, &zero) == 0);
    CHECK(signal(SIGUSR2, SIG_IGN) != SIG_ERR && sigprocmask(SIG_SETMASK, &old, NULL) == 0);

    // The parent must wake even though it ignores SIGUSR1. The child's
    // own posting must not be attributed to the parent's registration.
    pid_t parent = getpid();
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (kill(getpid(), SIGUSR1) != 0) _exit(1);
        usleep(20000);
        _exit(kill(parent, SIGUSR1) == 0 ? 0 : 1);
    }
    CHECK(kevent(q, NULL, 0, &k, 1, &timeout) == 1 && k.ident == SIGUSR1 && k.data == 1);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(kevent(q, NULL, 0, &k, 1, &zero) == 0);

    EV_SET(&k, SIGCHLD, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    CHECK(kevent(q, &k, 1, NULL, 0, NULL) == 0);
    child = fork();
    CHECK(child >= 0);
    if (child == 0) _exit(0);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(kevent(q, NULL, 0, &k, 1, &zero) == 1 && k.ident == SIGCHLD && k.data == 1);
    CHECK(close(q) == 0);
    return 0;
}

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
    CHECK(signal_events() == 0);
    puts("events probe passed");
    return 0;
}
