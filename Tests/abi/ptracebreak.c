// Install and remove a debugger breakpoint in a private executable page.
#include <sys/types.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <machine/reg.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(ok) do { if (!(ok)) { \
    fprintf(stderr, "ptrace break failed at line %d\n", __LINE__); exit(1); \
} } while (0)

__attribute__((noinline)) static void point(void)
{
    __asm__ volatile("" ::: "memory");
}

int main(void)
{
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) != 0 || raise(SIGSTOP) != 0)
            _exit(1);
        point();
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
#if defined(__aarch64__)
    uint32_t saved = 0, breakpoint = 0xd4200000, observed = 0; // BRK #0
#else
    uint8_t saved = 0, breakpoint = 0xcc, observed = 0; // INT3
#endif
    struct ptrace_io_desc io = {PIOD_READ_I, (void *)point, &saved, sizeof(saved)};
    CHECK(ptrace(PT_IO, child, (caddr_t)&io, 0) == 0 && io.piod_len == sizeof(saved));
    io.piod_op = PIOD_WRITE_I;
    io.piod_addr = &breakpoint;
    io.piod_len = sizeof(breakpoint);
    CHECK(ptrace(PT_IO, child, (caddr_t)&io, 0) == 0 && io.piod_len == sizeof(breakpoint));
    io.piod_op = PIOD_READ_I;
    io.piod_addr = &observed;
    io.piod_len = sizeof(observed);
    CHECK(ptrace(PT_IO, child, (caddr_t)&io, 0) == 0 && io.piod_len == sizeof(observed));
    CHECK(observed == breakpoint);
    CHECK(ptrace(PT_CONTINUE, child, (caddr_t)1, 0) == 0);
    pid_t waited = waitpid(child, &status, 0);
    if (waited != child || !WIFSTOPPED(status) || WSTOPSIG(status) != SIGTRAP)
        fprintf(stderr, "break wait pid=%d status=0x%x errno=%d\n", waited, status, errno);
    CHECK(waited == child && WIFSTOPPED(status) && WSTOPSIG(status) == SIGTRAP);
    struct reg regs;
    CHECK(ptrace(PT_GETREGS, child, (caddr_t)&regs, 0) == 0);
#if defined(__aarch64__)
    CHECK(regs.elr == (uintptr_t)point);
    regs.elr = (uintptr_t)point;
#else
    CHECK(regs.r_rip == (uintptr_t)point + 1);
    regs.r_rip = (uintptr_t)point;
#endif
    io.piod_op = PIOD_WRITE_I;
    io.piod_addr = &saved;
    io.piod_len = sizeof(saved);
    CHECK(ptrace(PT_IO, child, (caddr_t)&io, 0) == 0 && io.piod_len == sizeof(saved));
    CHECK(ptrace(PT_SETREGS, child, (caddr_t)&regs, 0) == 0);
    CHECK(ptrace(PT_CONTINUE, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("ptracebreak probe passed");
    return 0;
}
