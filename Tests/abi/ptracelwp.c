// The LWP event field distinguishes a signal stop from an exec stop.
#include <sys/types.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(ok) do { if (!(ok)) { \
    fprintf(stderr, "ptrace LWP failed at line %d errno=%d status=0x%x\n", \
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
        execl("/bin/sh", "sh", "-c", "exit 0", (char *)NULL);
        _exit(1);
    }
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
    struct ptrace_lwpinfo info;
    memset(&info, 0, sizeof(info));
    CHECK(ptrace(PT_LWPINFO, child, (caddr_t)&info, sizeof(info)) == 0);
    printf("initial LWP event=%d flags=0x%x\n", info.pl_event, info.pl_flags);
    CHECK(info.pl_event == PL_EVENT_SIGNAL);
    int mask = PTRACE_EXEC | PTRACE_FORK | PTRACE_LWP | PTRACE_VFORK;
    CHECK(ptrace(PT_SET_EVENT_MASK, child, (caddr_t)&mask, sizeof(mask)) == 0);
    int actual = 0;
    CHECK(ptrace(PT_GET_EVENT_MASK, child, (caddr_t)&actual, sizeof(actual)) == 0);
    CHECK(actual == mask);
    CHECK(ptrace(PT_CONTINUE, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status) &&
          WSTOPSIG(status) == SIGTRAP);
    memset(&info, 0, sizeof(info));
    CHECK(ptrace(PT_LWPINFO, child, (caddr_t)&info, sizeof(info)) == 0);
    printf("exec LWP event=%d flags=0x%x\n", info.pl_event, info.pl_flags);
    CHECK(info.pl_event == PL_EVENT_SIGNAL &&
          (info.pl_flags & (PL_FLAG_EXEC | PL_FLAG_SCX)) ==
          (PL_FLAG_EXEC | PL_FLAG_SCX));
    CHECK(ptrace(PT_CONTINUE, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) &&
          WEXITSTATUS(status) == 0);
    puts("ptracelwp probe passed");
    return 0;
}
