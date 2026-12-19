// Verify FreeBSD's amd64 ptrace segment and debug-register records.
#include <sys/types.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <machine/reg.h>
#include <machine/sysarch.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(ok) do { if (!(ok)) { \
    fprintf(stderr, "ptracex86 failed at line %d errno=%d\n", __LINE__, errno); \
    exit(1); \
} } while (0)

int main(void)
{
#if defined(__amd64__)
    int pipefd[2];
    CHECK(pipe(pipefd) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        close(pipefd[0]);
        void *fsbase = NULL;
        if (amd64_get_fsbase(&fsbase) != 0 ||
            write(pipefd[1], &fsbase, sizeof(fsbase)) != sizeof(fsbase) ||
            ptrace(PT_TRACE_ME, 0, NULL, 0) != 0 || raise(SIGSTOP) != 0)
            _exit(1);
        _exit(0);
    }
    close(pipefd[1]);
    void *expected_fsbase = NULL;
    CHECK(read(pipefd[0], &expected_fsbase, sizeof(expected_fsbase)) == sizeof(expected_fsbase));
    close(pipefd[0]);
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
    struct reg regs;
    CHECK(ptrace(PT_GETREGS, child, (caddr_t)&regs, 0) == 0);
    CHECK(regs.r_cs == 0x43 && regs.r_ss == 0x3b);
    uint64_t fsbase = 0, gsbase = 0;
    CHECK(ptrace(PT_GETFSBASE, child, (caddr_t)&fsbase, 0) == 0);
    CHECK(fsbase == (uintptr_t)expected_fsbase);
    CHECK(ptrace(PT_GETGSBASE, child, (caddr_t)&gsbase, 0) == 0);
    CHECK(ptrace(PT_SETFSBASE, child, (caddr_t)&fsbase, 0) == 0);
    CHECK(ptrace(PT_SETGSBASE, child, (caddr_t)&gsbase, 0) == 0);
    struct dbreg dbregs;
    memset(&dbregs, 0xa5, sizeof(dbregs));
    CHECK(sizeof(dbregs) == 128);
    CHECK(ptrace(PT_GETDBREGS, child, (caddr_t)&dbregs, 0) == 0);
    printf("initial dr6=0x%lx dr7=0x%lx\n",
           (unsigned long)dbregs.dr[6], (unsigned long)dbregs.dr[7]);
    for (int i = 4; i < 16; ++i)
        if (i != 6 && i != 7) CHECK(dbregs.dr[i] == 0);
    // An unarmed address record has no execution effect but must roundtrip.
    dbregs.dr[0] = (uintptr_t)expected_fsbase;
    CHECK(ptrace(PT_SETDBREGS, child, (caddr_t)&dbregs, 0) == 0);
    memset(&dbregs, 0, sizeof(dbregs));
    CHECK(ptrace(PT_GETDBREGS, child, (caddr_t)&dbregs, 0) == 0);
    CHECK(dbregs.dr[0] == (uintptr_t)expected_fsbase);
    CHECK(ptrace(PT_SETREGS, child, (caddr_t)&regs, 0) == 0);
    CHECK(ptrace(PT_CONTINUE, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
#endif
    puts("ptracex86 probe passed");
    return 0;
}
