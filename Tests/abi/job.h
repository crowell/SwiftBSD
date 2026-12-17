// The caller has already observed this child's SIGSTOP with WUNTRACED.
// Bound a broken delivery and reap the child even if sending failed.
#ifndef SWIFTBSD_ABI_JOB_H
#define SWIFTBSD_ABI_JOB_H

#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <unistd.h>

static int
job_result(pid_t child, int signo, int sent)
{
    int status;
    for (int i = 0; sent && i < 150; ++i) {
        pid_t pid = waitpid(child, &status, WNOHANG);
        if (pid == child) {
            if (signo == SIGKILL)
                return WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL;
            return WIFEXITED(status) && WEXITSTATUS(status) == 0;
        }
        if (pid == -1 && errno != EINTR)
            return 0;
        (void)usleep(20000);
    }
    (void)kill(child, SIGKILL);
    while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
    return 0;
}

#endif
