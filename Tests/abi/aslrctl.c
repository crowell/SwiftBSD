// FreeBSD procctl ASLR policy state used by unmodified GDB at inferior exec.
#include <sys/types.h>
#include <sys/procctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(ok) do { if (!(ok)) { \
    fprintf(stderr, "aslrctl failed at line %d errno=%d\n", __LINE__, errno); \
    exit(1); \
} } while (0)

int main(void)
{
    int original = -1;
    CHECK(procctl(P_PID, 0, PROC_ASLR_STATUS, &original) == 0);
    int policy = PROC_ASLR_FORCE_DISABLE;
    CHECK(procctl(P_PID, 0, PROC_ASLR_CTL, &policy) == 0);
    int status = -1;
    CHECK(procctl(P_PID, 0, PROC_ASLR_STATUS, &status) == 0);
    CHECK((status & ~PROC_ASLR_ACTIVE) == PROC_ASLR_FORCE_DISABLE);

    int pipefd[2];
    CHECK(pipe(pipefd) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        close(pipefd[0]);
        status = -1;
        if (procctl(P_PID, 0, PROC_ASLR_STATUS, &status) != 0 ||
            write(pipefd[1], &status, sizeof(status)) != sizeof(status))
            _exit(1);
        _exit(0);
    }
    close(pipefd[1]);
    status = -1;
    CHECK(read(pipefd[0], &status, sizeof(status)) == sizeof(status));
    close(pipefd[0]);
    CHECK((status & ~PROC_ASLR_ACTIVE) == PROC_ASLR_FORCE_DISABLE);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);

    policy = PROC_ASLR_NOFORCE;
    CHECK(procctl(P_PID, 0, PROC_ASLR_CTL, &policy) == 0);
    CHECK(procctl(P_PID, 0, PROC_ASLR_STATUS, &status) == 0);
    CHECK((status & ~PROC_ASLR_ACTIVE) == PROC_ASLR_NOFORCE);

    child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        for (;;) pause();
    }
    policy = PROC_ASLR_FORCE_DISABLE;
    CHECK(procctl(P_PID, child, PROC_ASLR_CTL, &policy) == 0);
    CHECK(procctl(P_PID, child, PROC_ASLR_STATUS, &status) == 0);
    CHECK((status & ~PROC_ASLR_ACTIVE) == PROC_ASLR_FORCE_DISABLE);
    CHECK(kill(child, SIGKILL) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFSIGNALED(status) &&
          WTERMSIG(status) == SIGKILL);
    printf("initial aslr status=0x%x\n", original);
    puts("aslrctl probe passed");
    return 0;
}
