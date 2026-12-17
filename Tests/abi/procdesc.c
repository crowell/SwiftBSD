// FreeBSD 15.2 process descriptors retain identity independently of waitpid.
#include <sys/procdesc.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "procdesc line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static pid_t
sleeper(int *fd, int flags)
{
    pid_t pid = pdfork(fd, flags);
    if (pid == 0) {
        alarm(5);
        for (;;)
            pause();
    }
    return pid;
}

int
main(void)
{
    int fd = -1, status = -1;
    pid_t id = 0;
    struct stat st;
    struct __wrusage ru;
    siginfo_t info;
    CHECK(pdfork(&fd, 0x10000) == -1 && errno == EINVAL);
    CHECK(pdgetpid(-1, &id) == -1 && errno == EBADF);
    CHECK(pdgetpid(STDOUT_FILENO, &id) == -1 && errno == EBADF);
    CHECK(pdkill(STDOUT_FILENO, 0) == -1 && errno == EBADF);
    CHECK(pdwait(STDOUT_FILENO, NULL, WEXITED, NULL, NULL) == -1 && errno == EINVAL);

    pid_t pid = sleeper(&fd, PD_CLOEXEC);
    CHECK(pid > 0 && fd >= 0);
    CHECK((fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0);
    CHECK(pdgetpid(fd, &id) == 0 && id == pid);
    CHECK(pdgetpid(fd, NULL) == -1 && errno == EFAULT);
    CHECK(pdkill(fd, 0) == 0);
    CHECK(pdkill(fd, -1) == -1 && errno == EINVAL);
    CHECK(fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && (st.st_mode & 0700) == 0700);
    CHECK(pdwait(fd, &status, 0, NULL, NULL) == -1 && errno == EINVAL);
    CHECK(pdwait(fd, &status, WEXITED | WNOHANG, NULL, NULL) == -1 && errno == EWOULDBLOCK);
    CHECK(status == -1);
    int alias = dup(fd);
    CHECK(alias >= 0 && close(fd) == 0);
    struct pollfd p = { .fd = alias, .events = POLLIN };
    CHECK(poll(&p, 1, 10) == 0);
    CHECK(pdkill(alias, SIGSTOP) == 0);
    CHECK(pdwait(alias, &status, WUNTRACED, NULL, NULL) == 0);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    CHECK(pdkill(alias, SIGCONT) == 0);
    CHECK(pdwait(alias, &status, WCONTINUED, NULL, NULL) == 0 && WIFCONTINUED(status));
    CHECK(pdkill(alias, SIGTERM) == 0);
    CHECK(poll(&p, 1, 3000) == 1 && (p.revents & POLLHUP));
    memset(&info, 0, sizeof(info));
    CHECK(pdwait(alias, &status, WEXITED, &ru, &info) == 0);
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGTERM);
    CHECK(info.si_pid == pid && info.si_code == CLD_KILLED && info.si_status == SIGTERM);
    CHECK(fstat(alias, &st) == 0 && S_ISREG(st.st_mode) && !(st.st_mode & 0700));
    CHECK(waitpid(pid, &status, 0) == pid && WIFSIGNALED(status));
    CHECK(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD);
    CHECK(pdwait(alias, &status, WEXITED, NULL, NULL) == 0 && WIFSIGNALED(status));
    CHECK(pdgetpid(alias, &id) == 0 && id == pid);
    CHECK(close(alias) == 0);

    // Only the last alias may kill a live child.
    pid = sleeper(&fd, 0);
    CHECK(pid > 0);
    alias = dup(fd);
    CHECK(alias >= 0 && close(fd) == 0);
    CHECK(waitpid(pid, &status, WNOHANG) == 0);
    CHECK(close(alias) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);

    int channel[2];
    CHECK(pipe(channel) == 0);
    pid = pdfork(&fd, PD_DAEMON);
    if (pid == 0) {
        char byte;
        close(channel[1]);
        _exit(read(channel[0], &byte, 1) == 1 ? 23 : 99);
    }
    CHECK(pid > 0 && close(channel[0]) == 0 && close(fd) == 0);
    CHECK(write(channel[1], "D", 1) == 1 && close(channel[1]) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 23);

    // PD_NOWAITPID is a separate reaping right. A blocking pdwait does
    // not consume status, and pid-based waits never see this child.
    pid = pdfork(&fd, PD_NOWAITPID);
    if (pid == 0) {
        usleep(30000);
        _exit(47);
    }
    CHECK(pid > 0);
    CHECK(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD);
    CHECK(pdwait(fd, &status, WEXITED, &ru, &info) == 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 47);
    CHECK(info.si_pid == pid && info.si_code == CLD_EXITED && info.si_status == 47);
    CHECK(pdwait(fd, &status, WEXITED | WNOHANG, NULL, NULL) == 0);
    CHECK(pdwait(fd, &status, WUNTRACED, NULL, NULL) == -1 && errno == ESRCH);
    CHECK(close(fd) == 0);
    puts("procdesc probe passed");
    return 0;
}
