// FreeBSD 15.2 libc dup3 and the direct F_DUP3FD command it wraps.
#include <sys/capsicum.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "dupflags line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define DENY(call, error) CHECK((call) == -1 && errno == (error))

int
main(int argc, char **argv)
{
    if (argc == 2) {
        DENY(fcntl(atoi(argv[1]), F_GETFD), EBADF);
        return 0;
    }

    int fd = open("/etc/passwd", O_RDONLY);
    int dst = open("/dev/null", O_WRONLY);
    CHECK(fd >= 0 && dst >= 0);
    const int both = FD_CLOEXEC | FD_CLOFORK;
    const int invalid = F_DUP3FD | (FD_RESOLVE_BENEATH << F_DUP3FD_SHIFT);
    DENY(fcntl(-1, invalid, dst), EINVAL);
    DENY(fcntl(fd, invalid, dst), EINVAL);
    DENY(dup3(fd, fd, O_CLOEXEC), EINVAL);
    DENY(dup3(-1, dst, O_CLOEXEC), EBADF);
    CHECK(write(dst, "x", 1) == 1 && fcntl(dst, F_GETFD) == 0);

    int async = 1;
    DENY(ioctl(dst, FIOASYNC, &async), EINVAL);
    async = 0;
    CHECK(ioctl(dst, FIOASYNC, &async) == 0);
    CHECK(close_range(dst, dst, CLOSE_RANGE_CLOEXEC | CLOSE_RANGE_CLOFORK) == 0);
    CHECK(fcntl(dst, F_GETFD) == both && fcntl(fd, F_GETFD) == 0);
    CHECK(close_range(dst, dst, CLOSE_RANGE_CLOFORK) == 0 && fcntl(dst, F_GETFD) == both);
    CHECK(close_range(~0U, ~0U, 0) == 0);
    DENY(close_range(dst, dst, 1), EINVAL);

    // Unlike dup3(), fixed fcntl accepts equal descriptors and ORs flags.
    CHECK(fcntl(fd, F_DUP2FD_CLOEXEC, fd) == fd);
    CHECK(fcntl(fd, F_DUP3FD | (FD_CLOFORK << F_DUP3FD_SHIFT), fd) == fd);
    CHECK(fcntl(fd, F_GETFD) == both);
    CHECK(dup3(fd, dst, 0) == dst && fcntl(dst, F_GETFD) == 0);
    CHECK(lseek(dst, 7, SEEK_SET) == 7 && lseek(fd, 0, SEEK_CUR) == 7);
    CHECK(fcntl(fd, F_SETFD, 0) == 0);

    cap_rights_t rights;
    CHECK(cap_rights_limit(fd, cap_rights_init(&rights, CAP_READ)) == 0);
    CHECK(dup3(fd, dst, O_CLOEXEC | O_CLOFORK) == dst);
    CHECK(fcntl(dst, F_GETFD) == both && fcntl(fd, F_GETFD) == 0);
    DENY(fcntl(dst, F_GETFL), ENOTCAPABLE);
    DENY(lseek(dst, 0, SEEK_SET), ENOTCAPABLE);

    int ex = dup(fd);
    CHECK(ex >= 0 && dup3(fd, ex, O_CLOEXEC) == ex);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        DENY(fcntl(dst, F_GETFD), EBADF);
        CHECK(fcntl(ex, F_GETFD) == FD_CLOEXEC);
        char arg[16];
        snprintf(arg, sizeof(arg), "%d", ex);
        execl(argv[0], argv[0], arg, (char *)NULL);
        _exit(2);
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(fcntl(dst, F_GETFD) == both && fcntl(ex, F_GETFD) == FD_CLOEXEC);
    CHECK(close(fd) == 0 && close(dst) == 0 && close(ex) == 0);
    puts("dupflags probe passed");
    return 0;
}
