// Attach from a sibling debugger, observe the trace stop, inspect the LWP,
// detach, and leave the original parent's final wait intact.
#include <sys/types.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <machine/reg.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(ok) do { if (!(ok)) { \
    fprintf(stderr, "ptraceattach failed at line %d errno=%d\n", __LINE__, errno); \
    exit(1); \
} } while (0)

int main(void)
{
    errno = 0;
    CHECK(ptrace(PT_ATTACH, getpid(), NULL, 0) == -1 && errno == EINVAL);
    int ready[2], hold[2];
    CHECK(pipe(ready) == 0 && pipe(hold) == 0);
    pid_t target = fork();
    CHECK(target >= 0);
    if (target == 0) {
        close(ready[0]);
        close(hold[1]);
        char byte = 'r';
        if (write(ready[1], &byte, 1) != 1 || read(hold[0], &byte, 1) != 1)
            _exit(1);
        _exit(7);
    }
    close(ready[1]);
    close(hold[0]);
    char byte;
    CHECK(read(ready[0], &byte, 1) == 1);
    close(ready[0]);
    pid_t tracer = fork();
    CHECK(tracer >= 0);
    if (tracer == 0) {
        CHECK(ptrace(PT_ATTACH, target, NULL, 0) == 0);
        int status;
        CHECK(waitpid(target, &status, 0) == target && WIFSTOPPED(status) &&
              WSTOPSIG(status) == SIGSTOP);
        struct reg regs;
        CHECK(ptrace(PT_GETREGS, target, (caddr_t)&regs, 0) == 0);
        struct ptrace_lwpinfo info = {0};
        CHECK(ptrace(PT_LWPINFO, target, (caddr_t)&info, sizeof(info)) == 0);
        CHECK(info.pl_lwpid != 0 && info.pl_event == PL_EVENT_NONE &&
              info.pl_flags == 0);
        errno = 0;
        CHECK(ptrace(PT_ATTACH, target, NULL, 0) == -1 && errno == EBUSY);
        CHECK(ptrace(PT_DETACH, target, (caddr_t)1, 0) == 0);
        _exit(0);
    }
    int status;
    CHECK(waitpid(tracer, &status, 0) == tracer && WIFEXITED(status) &&
          WEXITSTATUS(status) == 0);
    byte = 'c';
    CHECK(write(hold[1], &byte, 1) == 1);
    close(hold[1]);
    CHECK(waitpid(target, &status, 0) == target && WIFEXITED(status) &&
          WEXITSTATUS(status) == 7);

    target = fork();
    CHECK(target >= 0);
    if (target == 0) {
        for (;;) pause();
    }
    tracer = fork();
    CHECK(tracer >= 0);
    if (tracer == 0) {
        CHECK(setuid(65534) == 0);
        errno = 0;
        CHECK(ptrace(PT_ATTACH, target, NULL, 0) == -1 &&
              (errno == EPERM || errno == ESRCH));
        _exit(0);
    }
    CHECK(waitpid(tracer, &status, 0) == tracer && WIFEXITED(status) &&
          WEXITSTATUS(status) == 0);
    CHECK(kill(target, SIGKILL) == 0);
    CHECK(waitpid(target, &status, 0) == target && WIFSIGNALED(status) &&
          WTERMSIG(status) == SIGKILL);

    // FreeBSD accepts a signal on PT_DETACH after a synthetic attach stop,
    // but has no real signal notification to forward. The target remains.
    target = fork();
    CHECK(target >= 0);
    if (target == 0) {
        volatile sig_atomic_t spinning = 0;
        for (;;) spinning++;
    }
    tracer = fork();
    CHECK(tracer >= 0);
    if (tracer == 0) {
        CHECK(ptrace(PT_ATTACH, target, NULL, 0) == 0);
        CHECK(waitpid(target, &status, 0) == target && WIFSTOPPED(status) &&
              WSTOPSIG(status) == SIGSTOP);
        CHECK(ptrace(PT_DETACH, target, (caddr_t)1, SIGTERM) == 0);
        _exit(0);
    }
    CHECK(waitpid(tracer, &status, 0) == tracer && WIFEXITED(status) &&
          WEXITSTATUS(status) == 0);
    pid_t observed = 0;
    for (int i = 0; i < 10 && observed == 0; i++) {
        observed = waitpid(target, &status, WNOHANG);
        if (observed == 0) usleep(100000);
    }
    CHECK(observed == 0);
    CHECK(kill(target, SIGKILL) == 0);
    CHECK(waitpid(target, &status, 0) == target && WIFSIGNALED(status) &&
          WTERMSIG(status) == SIGKILL);

    // A real traced SIGUSR1 stop supplies a notification. PT_DETACH may
    // replace it with SIGTERM, which the original parent then reaps.
    target = fork();
    CHECK(target >= 0);
    if (target == 0) {
        volatile sig_atomic_t spinning = 0;
        for (;;) spinning++;
    }
    tracer = fork();
    CHECK(tracer >= 0);
    if (tracer == 0) {
        CHECK(ptrace(PT_ATTACH, target, NULL, 0) == 0);
        CHECK(waitpid(target, &status, 0) == target && WIFSTOPPED(status) &&
              WSTOPSIG(status) == SIGSTOP);
        CHECK(ptrace(PT_CONTINUE, target, (caddr_t)1, 0) == 0);
        CHECK(kill(target, SIGUSR1) == 0);
        CHECK(waitpid(target, &status, 0) == target && WIFSTOPPED(status) &&
              WSTOPSIG(status) == SIGUSR1);
        CHECK(ptrace(PT_DETACH, target, (caddr_t)1, SIGTERM) == 0);
        _exit(0);
    }
    CHECK(waitpid(tracer, &status, 0) == tracer && WIFEXITED(status) &&
          WEXITSTATUS(status) == 0);
    CHECK(waitpid(target, &status, 0) == target && WIFSIGNALED(status) &&
          WTERMSIG(status) == SIGTERM);

    // The tracer may replace a SIGSTOP event with a different signal on
    // PT_CONTINUE. The tracee must receive that signal, not SIGSTOP again.
    target = fork();
    CHECK(target >= 0);
    if (target == 0) {
        CHECK(ptrace(PT_TRACE_ME, 0, NULL, 0) == 0);
        CHECK(raise(SIGSTOP) == 0);
        for (;;) pause();
    }
    CHECK(waitpid(target, &status, 0) == target && WIFSTOPPED(status) &&
          WSTOPSIG(status) == SIGSTOP);
    CHECK(ptrace(PT_CONTINUE, target, (caddr_t)1, SIGTERM) == 0);
    CHECK(waitpid(target, &status, 0) == target && WIFSIGNALED(status) &&
          WTERMSIG(status) == SIGTERM);
    puts("ptraceattach probe passed");
    return 0;
}
