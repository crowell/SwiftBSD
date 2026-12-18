// FreeBSD 15.2 descriptor inheritance, process handles and remote dup.
#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/procdesc.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do {                                              \
    errno = 0;                                                        \
    if (!(expr)) {                                                    \
        fprintf(stderr, "processfork line %d failed (%s), errno %d\n", \
            __LINE__, #expr, errno);                                  \
        return 1;                                                     \
    }                                                                 \
} while (0)

int
main(void)
{
    int pd, status, pipefd[2];
    pid_t pid, id;
    CHECK(rfork(RFFDG | RFCFDG) == -1 && errno == EINVAL);
    CHECK(rfork(RFPROC | RFPROCDESC | RFFDG) == -1 && errno == EINVAL);
    CHECK(pdrfork(&pd, 0, RFPROC | RFFDG) == -1 && errno == EINVAL);
    CHECK(pdrfork(&pd, 16, RFPROC | RFPROCDESC | RFFDG) == -1 && errno == EINVAL);
    CHECK(pdopenpid(getpid(), PD_NOWAITPID) == -1 && errno == EINVAL);
    CHECK(pddupfd(0, 0, 1) == -1 && errno == EINVAL);
    CHECK(pddupfd(STDOUT_FILENO, 0, 0) == -1 && errno == EINVAL);
    CHECK(rfork(RFFDG) == 0);
    int file = open("/bin/sh", O_RDONLY);
    CHECK(file >= 0);
    umask(077);
    pid = rfork(RFPROC | RFCFDG);
    if (pid == 0)
        _exit(fcntl(file, F_GETFD) == -1 && errno == EBADF && umask(0) == 022 ? 0 : 11);
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(fcntl(file, F_GETFD) == 0 && umask(022) == 077);

    // The child's private table starts with an alias of our open file.
    // A remote dup shares the offset but starts close-on-exec.
    CHECK(pipe(pipefd) == 0);
    pid = rfork(RFPROC | RFFDG);
    if (pid == 0) {
        char ch;
        close(pipefd[1]);
        if (read(pipefd[0], &ch, 1) != 1 || lseek(file, 0, SEEK_CUR) != 37)
            _exit(12);
        if (rfork(RFCFDG) != 0)
            _exit(13);
        _exit(fcntl(file, F_GETFD) == -1 && errno == EBADF ? 0 : 14);
    }
    CHECK(pid > 0 && close(pipefd[0]) == 0);
    pd = pdopenpid(pid, PD_DAEMON | PD_CLOEXEC);
    CHECK(pd >= 0 && (fcntl(pd, F_GETFD) & FD_CLOEXEC));
    CHECK(pdgetpid(pd, &id) == 0 && id == pid);
    CHECK(pddupfd(pd, -1, 0) == -1 && errno == EBADF);
    int remote = pddupfd(pd, file, 0);
    CHECK(remote >= 0 && (fcntl(remote, F_GETFD) & FD_CLOEXEC));
    CHECK(lseek(remote, 37, SEEK_SET) == 37 && lseek(file, 0, SEEK_CUR) == 37);
    CHECK(close(remote) == 0 && close(file) == 0);
    CHECK(write(pipefd[1], "x", 1) == 1 && close(pipefd[1]) == 0);
    CHECK(pdwait(pd, &status, WEXITED, NULL, NULL) == 0 && status == 0);
    CHECK(pddupfd(pd, file, 0) == -1 && errno == ESRCH);
    CHECK(waitpid(pid, &status, 0) == pid && status == 0 && close(pd) == 0);

    pid = pdrfork(&pd, PD_CLOEXEC, RFPROC | RFPROCDESC | RFFDG | RFNOWAIT);
    if (pid == 0)
        _exit(49);
    CHECK(pid > 0 && (fcntl(pd, F_GETFD) & FD_CLOEXEC));
    CHECK(waitpid(pid, &status, WNOHANG) == -1 && errno == ECHILD);
    CHECK(pdwait(pd, &status, WEXITED, NULL, NULL) == 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 49 && close(pd) == 0);

    // A second open has its own kill-on-close rule, independent of aliases.
    pid = pdrfork(&pd, PD_DAEMON, RFPROC | RFPROCDESC | RFFDG);
    if (pid == 0) {
        sleep(3);
        _exit(15);
    }
    CHECK(pid > 0);
    int other = pdopenpid(pid, 0), alias = dup(other);
    CHECK(other >= 0 && alias >= 0 && close(other) == 0);
    CHECK(waitpid(pid, &status, WNOHANG) == 0 && close(alias) == 0);
    CHECK(pdwait(pd, &status, WEXITED, NULL, NULL) == 0);
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    CHECK(waitpid(pid, &status, 0) == pid && close(pd) == 0);
    // Capability mode permits opening a live child, masks other PID
    // lookups, and still enforces descriptor-specific wait rights.
    CHECK(feature_present("security_capabilities"));
    CHECK(feature_present("security_capability_mode"));
    CHECK(pipe(pipefd) == 0);
    pid = fork();
    if (pid == 0) {
        char ch;
        close(pipefd[1]);
        _exit(read(pipefd[0], &ch, 1) == 1 ? 21 : 22);
    }
    CHECK(pid > 0 && close(pipefd[0]) == 0);
    CHECK(cap_enter() == 0);
    CHECK(pdopenpid(getpid(), 0) == -1 && errno == ECAPMODE);
    CHECK(pdopenpid(getppid(), 0) == -1 && errno == ECAPMODE);
    CHECK(pdopenpid(-1, 0) == -1 && errno == ECAPMODE);
    CHECK(pdopenpid(pid, PD_NOWAITPID) == -1 && errno == EINVAL);
    pd = pdopenpid(pid, PD_DAEMON);
    CHECK(pd >= 0 && pdgetpid(pd, &id) == 0 && id == pid);
    alias = dup(pd);
    cap_rights_t rights;
    CHECK(alias >= 0 && cap_rights_limit(alias, cap_rights_init(&rights, CAP_PDGETPID)) == 0);
    CHECK(pdgetpid(alias, &id) == 0 && id == pid);
    CHECK(pdwait(alias, NULL, WEXITED | WNOHANG, NULL, NULL) == -1 && errno == ENOTCAPABLE);
    CHECK(write(pipefd[1], "y", 1) == 1 && close(pipefd[1]) == 0);
    CHECK(pdwait(pd, &status, WEXITED, NULL, NULL) == 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 21);
    CHECK(close(alias) == 0 && close(pd) == 0);
    puts("processfork probe passed");
    return 0;
}
