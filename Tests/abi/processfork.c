// FreeBSD 15.2 descriptor inheritance, process handles and remote dup.
#include <sys/param.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/user.h>
#include <sys/capsicum.h>
#include <sys/procdesc.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do {                                              \
    errno = 0;                                                        \
    if (!(expr)) {                                                    \
        fprintf(stderr, "processfork line %d failed (%s), errno %d\n", \
            __LINE__, #expr, errno);                                  \
        return 1;                                                     \
    }                                                                 \
} while (0)

// Observe the wait in the kernel rather than guessing how long it
// takes to enter a blocking syscall under software emulation.
static int
blocked(pid_t pid, const char *reason)
{
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    for (int i = 0; i < 500; ++i) {
        struct kinfo_proc kp;
        size_t n = sizeof(kp);
        CHECK(sysctl(mib, 4, &kp, &n, NULL, 0) == 0 && n == sizeof(kp));
        if (kp.ki_stat == 3 && (!reason || strcmp(kp.ki_wmesg, reason) == 0))
            return 0;
        usleep(1000);
    }
    return 1;
}

static int
replace_read(int socket)
{
    int a[2], b[2], status;
    CHECK((socket ? socketpair(AF_UNIX, SOCK_STREAM, 0, a) : pipe(a)) == 0);
    CHECK(pipe(b) == 0);
    int original = dup(a[0]);
    CHECK(original >= 0);
    pid_t pid = rfork(RFPROC);
    if (pid == 0) {
        char c;
        _exit(read(a[0], &c, 1) == 1 && c == 'a' ? 0 : 25);
    }
    CHECK(pid > 0 && blocked(pid, socket ? NULL : "piperd") == 0);
    CHECK(dup2(b[0], a[0]) == a[0]);
    CHECK(write(b[1], "b", 1) == 1 && write(a[1], "a", 1) == 1);
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    char c;
    CHECK(read(a[0], &c, 1) == 1 && c == 'b');
    CHECK(close(original) == 0 && read(a[1], &c, 1) == 0);
    CHECK(close(a[0]) == 0 && close(a[1]) == 0);
    CHECK(close(b[0]) == 0 && close(b[1]) == 0);
    return 0;
}

static int
replace_write(void)
{
    int a[2], b[2], status;
    char buf[512] = {0};
    CHECK(pipe(a) == 0 && pipe(b) == 0);
    CHECK(fcntl(a[1], F_SETFL, O_NONBLOCK) == 0);
    size_t filled = 0;
    while (write(a[1], buf, sizeof(buf)) == sizeof(buf))
        filled += sizeof(buf);
    int error = errno;
    CHECK(filled > 0 && error == EAGAIN);
    CHECK(fcntl(a[1], F_SETFL, 0) == 0);
    pid_t pid = rfork(RFPROC);
    if (pid == 0)
        _exit(write(a[1], "a", 1) == 1 ? 0 : 26);
    CHECK(pid > 0 && blocked(pid, "pipewr") == 0);
    CHECK(dup2(b[1], a[1]) == a[1]);
    while (filled > 0) {
        CHECK(read(a[0], buf, sizeof(buf)) == sizeof(buf));
        filled -= sizeof(buf);
    }
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(read(a[0], buf, 1) == 1 && buf[0] == 'a');
    CHECK(read(a[0], buf, 1) == 0);
    CHECK(close(a[0]) == 0 && close(a[1]) == 0);
    CHECK(close(b[0]) == 0 && close(b[1]) == 0);
    return 0;
}

int
main(void)
{
    CHECK(replace_read(0) == 0 && replace_read(1) == 0);
    CHECK(replace_write() == 0);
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

    // RFPROC shares the table, directory and umask. The descriptor exists
    // in that table even though only the parent's memory gets the number.
    char original[1024], path[1024];
    CHECK(getcwd(original, sizeof(original)) != NULL && chdir("/") == 0);
    file = open("/bin/sh", O_RDONLY);
    CHECK(file >= 0);
    int mirror = dup(file);
    CHECK(mirror >= 0 && fcntl(mirror, F_SETFD, FD_CLOFORK) == 0);
    int next = dup(file);
    CHECK(next >= 0 && close(next) == 0);
    pd = -1;
    pid = pdrfork(&pd, PD_DAEMON, RFPROC | RFPROCDESC);
    if (pid == 0) {
        if (kcmp(getpid(), getppid(), KCMP_FILES, 0, 0) != 0 ||
            pd != -1 || pdgetpid(next, &id) != 0 || id != getpid() ||
            fcntl(mirror, F_GETFD) != FD_CLOFORK)
            _exit(16);
        if (close(file) != 0 || open("/dev/null", O_WRONLY) != file ||
            chdir("/bin") != 0 || umask(077) != 022)
            _exit(17);
        if (rfork(RFFDG) != 0 || kcmp(getpid(), getppid(), KCMP_FILES, 0, 0) <= 0 ||
            fcntl(mirror, F_GETFD) != -1 || errno != EBADF ||
            close(file) != 0 || chdir("/") != 0 || umask(0) != 077)
            _exit(18);
        _exit(0);
    }
    CHECK(pid > 0 && pd == next && waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(getcwd(path, sizeof(path)) != NULL && strcmp(path, "/bin") == 0);
    CHECK(chdir(original) == 0 && umask(022) == 077);
    CHECK(fcntl(mirror, F_GETFD) == FD_CLOFORK && close(mirror) == 0);
    CHECK((fcntl(file, F_GETFL) & O_ACCMODE) == O_WRONLY);
    CHECK(close(file) == 0 && close(pd) == 0);

    // A nested member can split off an empty table. A successful exec
    // unshares before handling FD_CLOEXEC, leaving the parent fd intact.
    file = open("/bin/sh", O_RDONLY | O_CLOEXEC);
    CHECK(file >= 0);
    pid = rfork(RFPROC);
    if (pid == 0) {
        pid_t grandchild = rfork(RFPROC);
        if (grandchild == 0) {
            if (kcmp(getpid(), getppid(), KCMP_FILES, 0, 0) != 0 ||
                rfork(RFCFDG) != 0 || fcntl(file, F_GETFD) != -1 || errno != EBADF)
                _exit(19);
            _exit(0);
        }
        if (grandchild < 0 || waitpid(grandchild, &status, 0) != grandchild ||
            status != 0 || fcntl(file, F_GETFD) != FD_CLOEXEC)
            _exit(20);
        execl("/bin/sh", "sh", "-c", "exit 0", (char *)NULL);
        _exit(23);
    }
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(fcntl(file, F_GETFD) == FD_CLOEXEC && close(file) == 0);

    // The parent-side descriptor copyout is later than child creation.
    pid_t me = getpid();
    next = dup(STDOUT_FILENO);
    CHECK(next >= 0 && close(next) == 0);
    pid = pdrfork(NULL, PD_DAEMON, RFPROC | RFPROCDESC);
    int error = errno;
    if (getpid() != me)
        _exit(42);
    CHECK(pid == -1 && error == EFAULT);
    CHECK(pdgetpid(next, &id) == 0 && waitpid(id, &status, 0) == id);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 42 && close(next) == 0);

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
