// Inspect only our own opted-in, stopped children.
#include <sys/param.h>
#include <sys/sysctl.h>
#include <sys/user.h>
#include <sys/capsicum.h>
#include <sys/ptrace.h>
#include <sys/procctl.h>
#include <sys/procdesc.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "traceme line %d: %s, errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)

static int
exercise(int descriptor)
{
    int fd = -1, status = 0, events = -1;
    lwpid_t tid = -1;
    siginfo_t info = {0};
    pid_t child = descriptor ? pdfork(&fd, descriptor == 1 ? PD_PTRACE_CAP : 0) : fork();
    CHECK(child >= 0);
    if (!child) {
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) != 0) _exit(2);
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) != -1 || errno != EBUSY) _exit(3);
        int owner;
        if (procctl(P_PID, 0, PROC_TRACE_STATUS, &owner) != 0 || owner != getppid()) _exit(7);
        if (raise(SIGSTOP) != 0) _exit(4);
        if (raise(SIGTRAP) != 0) _exit(5);
        execl("/bin/sh", "sh", "-c", "exit 37", (char *)NULL);
        _exit(6);
    }
#define TRACE(op, p, n) (descriptor == 1 ? pdptrace((op), fd, -1, (p), (n)) : \
    ptrace((op), child, (caddr_t)(p), (n)))
    CHECK(wait6(P_PID, child, &status, WTRAPPED | WNOWAIT | WEXITED, NULL, &info) == child);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    CHECK(info.si_code == CLD_TRAPPED && info.si_status == SIGSTOP && info.si_pid == child);
    CHECK(TRACE(PT_GETNUMLWPS, NULL, 0) == -1 && errno == EBUSY);
    if (descriptor)
        CHECK(pdwait(fd, &status, WTRAPPED, NULL, &info) == 0 && info.si_code == CLD_TRAPPED);
    else
        CHECK(waitpid(child, &status, 0) == child);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    if (descriptor == 2)
        CHECK(pdptrace(PT_GETNUMLWPS, fd, -1, NULL, 0) == -1 && errno == ENOTCAPABLE);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, child};
    struct kinfo_proc kp;
    size_t size = sizeof(kp);
    CHECK(sysctl(mib, nitems(mib), &kp, &size, NULL, 0) == 0 && size == sizeof(kp));
    CHECK((kp.ki_flag & 0x800) && kp.ki_stat == 4); // P_TRACED, SSTOP
    CHECK(TRACE(PT_GETNUMLWPS, NULL, 0) == 1);
    CHECK(TRACE(PT_GETLWPLIST, &tid, 1) == 1 && tid > 0);
    int aslr = 0;
    CHECK(procctl(P_PID, child, PROC_ASLR_STATUS, &aslr) == 0);
    CHECK((aslr & ~PROC_ASLR_ACTIVE) == PROC_ASLR_NOFORCE);
    CHECK(TRACE(PT_SUSPEND, NULL, 0) == 0);
    CHECK(TRACE(PT_RESUME, NULL, 0) == 0);
    CHECK(TRACE(PT_GETLWPLIST, &tid, 0) == -1 && errno == EINVAL);
    CHECK(TRACE(PT_GET_EVENT_MASK, &events, sizeof(events)) == 0 && events == PTRACE_DEFAULT);
    if (descriptor == 2) {
        events = 0;
        CHECK(TRACE(PT_SET_EVENT_MASK, &events, sizeof(events)) == 0);
        events = -1;
        CHECK(TRACE(PT_GET_EVENT_MASK, &events, sizeof(events)) == 0 && events == 0);
    }
    CHECK(TRACE(PT_CONTINUE, (void *)1, -1) == -1 && errno == EINVAL);
    if (descriptor == 1) {
        CHECK(pdptrace(PT_GETNUMLWPS, fd, tid, NULL, 0) == 1);
        CHECK(pdptrace(PT_GETNUMLWPS, fd, 0, NULL, 0) == -1 && errno == ESRCH);
        int restricted = dup(fd);
        cap_rights_t rights;
        CHECK(restricted >= 0 && cap_rights_limit(restricted, cap_rights_init(&rights, CAP_PDGETPID)) == 0);
        CHECK(pdptrace(PT_GETNUMLWPS, restricted, -1, NULL, 0) == -1 && errno == ENOTCAPABLE);
        close(restricted);
    }
    CHECK(TRACE(PT_CONTINUE, (void *)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status) && WSTOPSIG(status) == SIGTRAP);
    CHECK(TRACE(PT_CONTINUE, (void *)1, 0) == 0);
    if (descriptor != 2) {
        CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status) && WSTOPSIG(status) == SIGTRAP);
        CHECK(TRACE(PT_DETACH, (void *)1, 0) == 0);
    }
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 37);
    if (descriptor) CHECK(close(fd) == 0);
    return 0;
}

static int
inspect_write(void)
{
    static char word[] = "parent";
    char copy[sizeof(word)] = {0};
    int fd[2], status;
    struct ptrace_lwpinfo pl;
    struct ptrace_sc_ret result;
    syscallarg_t args[8];

    CHECK(pipe(fd) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) || raise(SIGSTOP)) _exit(1);
        word[0] = 'P';
        _exit(write(fd[1], word, sizeof(word)) == sizeof(word) ? 0 : 2);
    }
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
    for (int n = 0; ; n++) {
        CHECK(n < 64);
        CHECK(ptrace(PT_SYSCALL, child, (caddr_t)1, 0) == 0);
        CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
        CHECK(ptrace(PT_LWPINFO, child, (caddr_t)&pl, sizeof(pl)) == 0);
        if ((pl.pl_flags & PL_FLAG_SCE) && pl.pl_syscall_code == SYS_write) break;
    }
    fprintf(stderr, "SCE event=%d flags=0x%x\n", pl.pl_event, pl.pl_flags);
    CHECK(pl.pl_event == PL_EVENT_SIGNAL);
    CHECK(pl.pl_syscall_narg == 3);
    memset(args, 0xff, sizeof(args));
    CHECK(ptrace(PT_GET_SC_ARGS, pl.pl_lwpid, (caddr_t)args, sizeof(args)) == 0);
    CHECK(args[0] == fd[1] && args[1] == (uintptr_t)word && args[2] == sizeof(word));
    for (int i = 3; i < 8; i++) CHECK(args[i] == 0);
    CHECK(ptrace(PT_GET_SC_RET, child, (caddr_t)&result, sizeof(result)) == -1 && errno == EINVAL);
    // Same virtual address, private copies after fork.
    struct ptrace_io_desc io = { PIOD_READ_D, word, copy, sizeof(copy) };
    CHECK(ptrace(PT_IO, child, (caddr_t)&io, 0) == 0 && io.piod_len == sizeof(copy));
    CHECK(memcmp(copy, "Parent", sizeof(copy)) == 0 && strcmp(word, "parent") == 0);
    char changed[] = "Child!";
    io.piod_op = PIOD_WRITE_D;
    io.piod_addr = changed;
    io.piod_len = sizeof(changed);
    CHECK(ptrace(PT_IO, child, (caddr_t)&io, 0) == 0 && io.piod_len == sizeof(changed));
    io.piod_op = PIOD_READ_D;
    io.piod_addr = copy;
    io.piod_len = sizeof(copy);
    CHECK(ptrace(PT_IO, child, (caddr_t)&io, 0) == 0 && io.piod_len == sizeof(copy));
    CHECK(memcmp(copy, changed, sizeof(copy)) == 0 && strcmp(word, "parent") == 0);
    CHECK(ptrace(PT_SYSCALL, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
    CHECK(ptrace(PT_LWPINFO, child, (caddr_t)&pl, sizeof(pl)) == 0);
    fprintf(stderr, "SCX event=%d flags=0x%x\n", pl.pl_event, pl.pl_flags);
    CHECK(pl.pl_event == PL_EVENT_SIGNAL);
    CHECK((pl.pl_flags & PL_FLAG_SCX) && pl.pl_syscall_code == SYS_write);
    CHECK(ptrace(PT_GET_SC_RET, pl.pl_lwpid, (caddr_t)&result, sizeof(result)) == 0);
    CHECK(result.sr_error == 0 && result.sr_retval[0] == sizeof(word));
    CHECK(ptrace(PT_DETACH, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    close(fd[1]);
    CHECK(read(fd[0], copy, sizeof(copy)) == sizeof(copy) && !memcmp(copy, changed, sizeof(copy)));
    close(fd[0]);
    return 0;
}

static void
child_notice(int signo)
{
    (void)signo;
}

// The intermediate process survives the debugger. Its child exits under
// PT_FOLLOW_FORK, then the debugger either waits or exits without waiting.
static int
follow_exit(int abandon, int gate)
{
    int status;
    sigset_t set;
    struct sigaction sa = { .sa_handler = child_notice, .sa_flags = SA_NOCLDSTOP };
    sigemptyset(&sa.sa_mask);
    sigemptyset(&set);
    sigaddset(&set, SIGCHLD);
    CHECK(sigprocmask(SIG_BLOCK, &set, NULL) == 0);
    CHECK(sigaction(SIGCHLD, &sa, NULL) == 0);
    pid_t parent = fork();
    CHECK(parent >= 0);
    if (!parent) {
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) || raise(SIGSTOP)) _exit(2);
        pid_t child = fork();
        if (child < 0) _exit(3);
        if (!child) _exit(42);
        struct timespec limit = {5, 0};
        siginfo_t info;
        if (abandon) {
            // The outer reaper opens the gate once the debugger has exited.
            // A zombie loses P_TRACED at exit and goes to the reaper.
            char c;
            if (read(gate, &c, 1) != 1) _exit(6);
            if (waitpid(child, &status, WNOHANG) != -1 || errno != ECHILD) _exit(7);
            _exit(0);
        }
        if (sigtimedwait(&set, &info, &limit) != SIGCHLD || info.si_pid != child ||
            info.si_code != CLD_EXITED || info.si_status != 42) _exit(4);
        if (waitpid(child, &status, 0) != child || !WIFEXITED(status) || WEXITSTATUS(status) != 42) _exit(5);
        _exit(0);
    }
    CHECK(waitpid(parent, &status, 0) == parent && WIFSTOPPED(status));
    CHECK(ptrace(PT_FOLLOW_FORK, parent, NULL, 1) == 0);
    CHECK(ptrace(PT_CONTINUE, parent, (caddr_t)1, 0) == 0);
    pid_t child = 0, reported = 0;
    for (int i = 0; i < 2; i++) {
        struct ptrace_lwpinfo pl;
        pid_t stopped = wait(&status);
        CHECK(stopped > 0 && WIFSTOPPED(status));
        CHECK(ptrace(PT_LWPINFO, stopped, (caddr_t)&pl, sizeof(pl)) == 0);
        if (stopped == parent) {
            CHECK(pl.pl_flags & PL_FLAG_FORKED);
            reported = pl.pl_child_pid;
        } else {
            CHECK(pl.pl_flags & PL_FLAG_CHILD);
            child = stopped;
        }
    }
    CHECK(child > 0 && reported == child);
    CHECK(ptrace(PT_DETACH, parent, (caddr_t)1, 0) == 0);
    CHECK(ptrace(PT_CONTINUE, child, (caddr_t)1, 0) == 0);
    CHECK(wait6(P_PID, child, &status, WEXITED | WNOWAIT, NULL, NULL) == child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 42);
    if (abandon) return 0;
    CHECK(waitpid(child, &status, 0) == child);
    CHECK(waitpid(parent, &status, 0) == parent && status == 0);
    struct timespec zero = {0};
    CHECK(sigtimedwait(&set, NULL, &zero) == -1 && errno == EAGAIN);
    return 0;
}

int
main(void)
{
    alarm(15);
    CHECK(pdptrace(PT_GETNUMLWPS, -1, -1, NULL, 0) == -1 && errno == EBADF);
    CHECK(pdptrace(PT_GETNUMLWPS, STDOUT_FILENO, -1, NULL, 0) == -1 && errno == EINVAL);
    // An ordinary job stop never authorizes debugger operations.
    int status;
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        raise(SIGSTOP);
        _exit(0);
    }
    CHECK(waitpid(child, &status, WUNTRACED) == child && WIFSTOPPED(status));
    CHECK(ptrace(PT_GETNUMLWPS, child, NULL, 0) == -1 && errno == EPERM);
    CHECK(kill(child, SIGCONT) == 0);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(exercise(0) == 0);
    CHECK(exercise(1) == 0);
    CHECK(exercise(2) == 0);
    CHECK(inspect_write() == 0);
    CHECK(procctl(P_PID, 0, PROC_REAP_ACQUIRE, NULL) == 0);
    for (int abandon = 0; abandon <= 1; abandon++) {
        int gate[2];
        CHECK(pipe(gate) == 0);
        pid_t debugger = fork();
        CHECK(debugger >= 0);
        if (!debugger) _exit(follow_exit(abandon, gate[0]));
        CHECK(waitpid(debugger, &status, 0) == debugger && status == 0);
        if (abandon) {
            CHECK(wait(&status) > 0 && WIFEXITED(status) && WEXITSTATUS(status) == 42);
            CHECK(write(gate[1], "x", 1) == 1);
            CHECK(wait(&status) > 0 && status == 0);
        }
        close(gate[0]);
        close(gate[1]);
        CHECK(wait(&status) == -1 && errno == ECHILD);
    }
    CHECK(procctl(P_PID, 0, PROC_REAP_RELEASE, NULL) == 0);
    puts("traceme probe passed");
    return 0;
}
