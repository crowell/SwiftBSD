// Exercise revoke only on the slave of this process's new disposable PTY.
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "revoke line %d failed (%s), errno %d\n",        \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(master >= 0);
    CHECK(grantpt(master) == 0 && unlockpt(master) == 0);
    const char *path = ptsname(master);
    CHECK(path != NULL && strncmp(path, "/dev/pts/", 9) == 0);
    int flags = O_RDWR | O_NOCTTY | O_NONBLOCK;
    int a = open(path, flags), b = open(path, flags), alias = dup(a);
    CHECK(a >= 0 && b >= 0 && alias >= 0);
    struct stat st;
    struct termios t;
    CHECK(fstat(a, &st) == 0 && S_ISCHR(st.st_mode) && st.st_uid == geteuid());
    if (geteuid() == 0) {
        pid_t unauthorized = fork();
        CHECK(unauthorized >= 0);
        if (unauthorized == 0) {
            CHECK(setuid(65534) == 0);
            CHECK(revoke(path) == -1 && errno == EPERM);
            _exit(0);
        }
        int status;
        CHECK(waitpid(unauthorized, &status, 0) == unauthorized && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    CHECK(tcgetattr(a, &t) == 0);
    CHECK(revoke(path) == 0);
    CHECK(fcntl(alias, F_GETFD) >= 0);
    struct pollfd fds[] = { { a, POLLIN, 0 }, { b, POLLIN, 0 }, { alias, POLLIN, 0 } };
    CHECK(poll(fds, 3, 0) == 3);
    for (int i = 0; i < 3; ++i)
        CHECK((fds[i].revents & POLLHUP) != 0);
    char byte;
    CHECK(read(a, &byte, 1) == 0);
    CHECK(write(alias, "x", 1) == -1 && errno == ENXIO);
    CHECK(tcgetattr(b, &t) == -1 && errno == ENOTTY);
    CHECK(fstat(alias, &st) == -1 && errno == EBADF);
    int fresh = open(path, flags);
    CHECK(fresh >= 0 && tcgetattr(fresh, &t) == 0);
    CHECK(close(a) == 0 && close(b) == 0 && close(alias) == 0);
    cfmakeraw(&t);
    CHECK(tcsetattr(fresh, TCSANOW, &t) == 0);
    CHECK(write(master, "N", 1) == 1 && read(fresh, &byte, 1) == 1 && byte == 'N');
    CHECK(write(fresh, "M", 1) == 1 && read(master, &byte, 1) == 1 && byte == 'M');
    CHECK(close(fresh) == 0 && close(master) == 0);
    puts("revoke probe passed");
    return 0;
}
