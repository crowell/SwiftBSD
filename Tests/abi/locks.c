// FreeBSD 15.2 advisory locks, including a real sleeping and interrupted waiter.
#include <sys/file.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "locks line %d failed (%s), errno %d\n",         \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static volatile sig_atomic_t caught;

static void
receive(int signo)
{
    caught = signo;
}

static int
waiter(int owner, int next, int notify)
{
    struct sigaction action = { .sa_handler = receive };
    CHECK(sigemptyset(&action.sa_mask) == 0);
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    CHECK(close(owner) == 0);
    CHECK(flock(next, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK);
    CHECK(write(notify, "R", 1) == 1);
    CHECK(flock(next, LOCK_EX) == -1 && errno == EINTR && caught == SIGUSR1);
    CHECK(write(notify, "I", 1) == 1);
    CHECK(flock(next, LOCK_EX) == 0);
    CHECK(write(notify, "A", 1) == 1);
    // Exit while holding the lock. The parent must be able to reacquire.
    return 0;
}

static int
owner_test(int owner, int notify, pid_t child)
{
    struct pollfd event = { .fd = notify, .events = POLLIN };
    char state;
    CHECK(poll(&event, 1, 5000) == 1 && read(notify, &state, 1) == 1 && state == 'R');
    CHECK(poll(&event, 1, 50) == 0);
    CHECK(kill(child, SIGUSR1) == 0);
    CHECK(poll(&event, 1, 5000) == 1 && read(notify, &state, 1) == 1 && state == 'I');
    CHECK(poll(&event, 1, 50) == 0);
    CHECK(flock(owner, LOCK_UN) == 0);
    CHECK(poll(&event, 1, 5000) == 1 && read(notify, &state, 1) == 1 && state == 'A');
    return 0;
}

int
main(void)
{
    const char *path = "/tmp/locks";
    int owner = open(path, O_CREAT | O_EXCL | O_RDWR | O_EXLOCK, 0600);
    CHECK(owner >= 0);
    CHECK(write(owner, "X", 1) == 1);
    CHECK(open(path, O_RDWR | O_TRUNC | O_EXLOCK | O_NONBLOCK) == -1 && errno == EWOULDBLOCK);
    int next = open(path, O_RDONLY | O_NONBLOCK);
    char data;
    CHECK(next >= 0 && read(next, &data, 1) == 1 && data == 'X');
    CHECK(unlink(path) == 0);
    int alias = dup(owner);
    CHECK(alias >= 0 && close(owner) == 0);
    CHECK(flock(next, LOCK_SH | LOCK_NB) == -1 && errno == EWOULDBLOCK);
    CHECK(flock(alias, LOCK_SH) == 0 && flock(next, LOCK_SH) == 0);
    CHECK(flock(next, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK);
    CHECK(flock(alias, LOCK_EX | LOCK_NB) == -1 && errno == EWOULDBLOCK);
    CHECK(flock(next, LOCK_UN) == 0 && flock(alias, LOCK_EX | LOCK_NB) == 0);

    int notify[2], status;
    CHECK(pipe(notify) == 0);
    CHECK(flock(notify[0], LOCK_SH) == -1 && errno == EOPNOTSUPP);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        close(notify[0]);
        _exit(waiter(alias, next, notify[1]));
    }
    close(notify[1]);
    CHECK(close(next) == 0);
    int result = owner_test(alias, notify[0], child);
    if (result != 0)
        kill(child, SIGKILL);
    CHECK(waitpid(child, &status, 0) == child && status == 0 && result == 0);
    CHECK(close(notify[0]) == 0);
    CHECK(flock(alias, LOCK_EX | LOCK_NB) == 0 && close(alias) == 0);
    CHECK(flock(alias, LOCK_UN) == -1 && errno == EBADF);
    puts("locks probe passed");
    return 0;
}
