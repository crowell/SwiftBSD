// Verify procctl delivery through a real orphaned child. The pipe
// handshake makes registration precede parent exit without a sleep.
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/procctl.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(expr) do {                                                 \
    if (!(expr)) {                                                       \
        fprintf(stderr, "parent line %d failed (%s), errno %d\n",         \
            __LINE__, #expr, errno);                                     \
        return 1;                                                        \
    }                                                                    \
} while (0)

static volatile sig_atomic_t caught;
static void handler(int signo) { caught = signo; }

static int
parent(int result)
{
    int ready[2], value = SIGUSR2;
    CHECK(pipe(ready) == 0);
    CHECK(procctl(P_PID, 0, PROC_PDEATHSIG_CTL, &value) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid != 0) {
        char ch;
        CHECK(close(ready[1]) == 0 && read(ready[0], &ch, 1) == 1 && ch == 'R');
        return 0;
    }
    CHECK(procctl(P_PID, 0, PROC_PDEATHSIG_STATUS, &value) == 0 && value == 0);
    struct sigaction sa = { .sa_handler = handler };
    sigemptyset(&sa.sa_mask);
    CHECK(sigaction(SIGUSR1, &sa, NULL) == 0);
    sigset_t mask, previous;
    sigemptyset(&mask);
    sigaddset(&mask, SIGUSR1);
    CHECK(sigprocmask(SIG_BLOCK, &mask, &previous) == 0);
    value = SIGUSR1;
    CHECK(procctl(P_PID, getpid(), PROC_PDEATHSIG_CTL, &value) == 0);
    CHECK(procctl(P_PID, 0, PROC_PDEATHSIG_STATUS, &value) == 0 && value == SIGUSR1);
    alarm(4);
    CHECK(write(ready[1], "R", 1) == 1);
    while (!caught)
        sigsuspend(&previous);
    CHECK(caught == SIGUSR1 && getppid() == 1);
    CHECK(write(result, "P", 1) == 1);
    return 0;
}

int
main(void)
{
    int done[2], status, value = -1;
    CHECK(procctl(P_PID, 0, PROC_PDEATHSIG_CTL, &value) == -1 && errno == EINVAL);
    int stock = getenv("STOCK_FREEBSD_TEST") != NULL;
    CHECK(procctl(P_PID, 0, PROC_WXMAP_STATUS, &value) == 0);
    if (!stock)
        CHECK(value & PROC_WXORX_ENFORCE);
    value = PROC_WX_MAPPINGS_PERMIT;
    if (stock)
        CHECK(procctl(P_PID, 0, PROC_WXMAP_CTL, &value) == 0);
    else
        CHECK(procctl(P_PID, 0, PROC_WXMAP_CTL, &value) == -1 && errno == EOPNOTSUPP);
    value = PROC_WX_MAPPINGS_DISALLOW_EXEC;
    CHECK(procctl(P_PID, 0, PROC_WXMAP_CTL, &value) == 0);
    CHECK(procctl(P_PID, 0, PROC_WXMAP_STATUS, &value) == 0);
    int policy = stock ? PROC_WX_MAPPINGS_PERMIT : PROC_WXORX_ENFORCE;
    CHECK(value == (policy | PROC_WX_MAPPINGS_DISALLOW_EXEC));
    CHECK(pipe(done) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0)
        _exit(parent(done[1]));
    CHECK(close(done[1]) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    struct pollfd fd = { .fd = done[0], .events = POLLIN };
    char ch;
    CHECK(poll(&fd, 1, 5000) == 1 && read(done[0], &ch, 1) == 1 && ch == 'P');
    puts("parent probe passed");
    return 0;
}
