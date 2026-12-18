// Verify procctl delivery through a real orphaned child. The pipe
// handshake makes registration precede parent exit without a sleep.
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/procctl.h>
#include <sys/mman.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <sys/user.h>
#include <stdint.h>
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

// OOM protection is a process attribute, including for MADV_PROTECT.
// Observe it through the real FreeBSD 15.2 kinfo_proc structure.
static int
protected_state(pid_t pid)
{
    struct kinfo_proc row;
    size_t size = sizeof(row);
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, pid };
    if (sysctl(mib, 4, &row, &size, NULL, 0) || size != sizeof(row) || row.ki_pid != pid)
        return -1;
    return ((row.ki_flag & P_PROTECTED) ? 1 : 0) |
        ((row.ki_flag2 & P2_INHERIT_PROTECTED) ? 2 : 0);
}

static int
protection(void)
{
    int flags = PPROT_CLEAR, status, gate[2];
    CHECK(procctl(P_PID, 0, PROC_SPROTECT, NULL) == -1 && errno == EFAULT);
    CHECK(procctl(P_PID, 0, PROC_SPROTECT, &(int){0}) == -1 && errno == EINVAL);
    CHECK(procctl(P_PID, 0, PROC_SPROTECT, &(int){0x41}) == -1 && errno == EINVAL);
    CHECK(procctl(P_PID, 999999, PROC_SPROTECT, &flags) == -1 && errno == ESRCH);
    CHECK(procctl(P_PID, 0, PROC_SPROTECT, &flags) == 0);
    CHECK(protected_state(getpid()) == 0);
    CHECK(madvise((void *)(uintptr_t)-1, 4096, MADV_PROTECT) == 0);
    CHECK(protected_state(getpid()) == 1);
    CHECK(pipe(gate) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        char c;
        CHECK(close(gate[1]) == 0 && read(gate[0], &c, 1) == 1);
        CHECK(protected_state(getpid()) == 3);
        CHECK(setpgid(0, 0) == 0);
        CHECK(procctl(P_PGID, getpgrp(), PROC_SPROTECT, &flags) == 0);
        CHECK(protected_state(getpid()) == 0);
        CHECK(setuid(65534) == 0);
        flags = PPROT_SET;
        CHECK(procctl(P_PID, 0, PROC_SPROTECT, &flags) == -1 && errno == EPERM);
        CHECK(madvise(NULL, 0, MADV_PROTECT) == -1 && errno == EPERM);
        _exit(0);
    }
    CHECK(protected_state(child) == 0);
    flags = PPROT_SET | PPROT_DESCEND | PPROT_INHERIT;
    CHECK(procctl(P_PID, getpid(), PROC_SPROTECT, &flags) == 0);
    CHECK(protected_state(child) == 3 && protected_state(getpid()) == 3);
    CHECK(close(gate[0]) == 0 && write(gate[1], "x", 1) == 1 && close(gate[1]) == 0);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    child = fork();
    CHECK(child >= 0);
    if (child == 0)
        _exit(protected_state(getpid()) == 3 ? 0 : 1);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(procctl(P_PID, 0, PROC_SPROTECT, &(int){PPROT_CLEAR}) == 0);
    CHECK(protected_state(getpid()) == 0);
    return 0;
}

int
main(void)
{
    CHECK(protection() == 0);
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
