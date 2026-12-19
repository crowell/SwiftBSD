// Compare the FreeBSD machine register records while a traced child is stopped.
#include <sys/types.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <machine/reg.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(ok) do { if (!(ok)) { \
    fprintf(stderr, "ptrace regs failed at line %d\n", __LINE__); exit(1); \
} } while (0)

int main(void)
{
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) != 0 || raise(SIGSTOP) != 0)
            _exit(1);
        _exit(0);
    }

    int status;
    struct reg regs;
    struct fpreg fpregs;
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
    CHECK(ptrace(PT_GETREGS, child, (caddr_t)&regs, 0) == 0);
#if defined(__aarch64__)
    CHECK(regs.elr != 0 && regs.sp != 0);
#elif defined(__amd64__)
    CHECK(regs.r_rip != 0 && regs.r_rsp != 0);
#else
#error Unsupported test architecture
#endif
    CHECK(ptrace(PT_GETFPREGS, child, (caddr_t)&fpregs, 0) == 0);
    CHECK(ptrace(PT_SETREGS, child, (caddr_t)&regs, 0) == 0);
    CHECK(ptrace(PT_SETFPREGS, child, (caddr_t)&fpregs, 0) == 0);
    CHECK(ptrace(PT_CONTINUE, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("ptraceregs probe passed");
    return 0;
}
