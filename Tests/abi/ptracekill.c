// A debugger kill of a stopped tracee must report SIGKILL to waitpid.
#include <sys/types.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(ok) do { if (!(ok)) { \
    fprintf(stderr, "ptrace kill failed at line %d errno=%d status=0x%x\n", \
        __LINE__, errno, status); exit(1); \
} } while (0)

int main(void)
{
    int status = 0;
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) != 0 || raise(SIGSTOP) != 0)
            _exit(1);
        pause();
        _exit(1);
    }
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
    CHECK(ptrace(PT_KILL, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFSIGNALED(status) &&
          WTERMSIG(status) == SIGKILL);
    puts("ptracekill probe passed");
    return 0;
}
