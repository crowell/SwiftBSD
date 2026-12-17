// Cooperative tracing of our own children. No external attachment, memory,
// register access, stepping, signal injection or PC changes.
#include <sys/param.h>
#include <sys/sysctl.h>
#include <sys/user.h>
#include <sys/capsicum.h>
#include <sys/ptrace.h>
#include <sys/procctl.h>
#include <sys/procdesc.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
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
    puts("traceme probe passed");
    return 0;
}
