// FreeBSD 15.2 guest PTY test. All communication stays on one local pair.
#include <sys/ioctl.h>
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
        fprintf(stderr, "pty line %d failed (%s), errno %d\n",          \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static int
ready(int fd, short events, int timeout)
{
    struct pollfd pfd = { .fd = fd, .events = events };
    int n;
    do {
        n = poll(&pfd, 1, timeout);
    } while (n == -1 && errno == EINTR);
    if (n <= 0)
        return n;
    return (pfd.revents & events) != 0 ? 1 : -1;
}

static int
expect(int fd, const void *data, size_t length)
{
    const unsigned char *next = data;
    unsigned char bytes[64];
    while (length != 0) {
        if (ready(fd, POLLIN, 5000) != 1)
            return 0;
        ssize_t n = read(fd, bytes, length < sizeof(bytes) ? length : sizeof(bytes));
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0 || memcmp(bytes, next, (size_t)n) != 0)
            return 0;
        next += n;
        length -= (size_t)n;
    }
    return 1;
}

static int
shell(int master, int slave)
{
    CHECK(close(master) == 0);
    CHECK(setsid() == getpid());
    CHECK(ioctl(slave, TIOCSCTTY, NULL) == 0);
    CHECK(tcsetpgrp(slave, getpgrp()) == 0);
    CHECK(tcgetpgrp(slave) == getpgrp());
    for (int fd = 0; fd <= 2; ++fd)
        CHECK(dup2(slave, fd) == fd);
    if (slave > 2)
        CHECK(close(slave) == 0);
    // Interpret only this constant script. PTY input is read as data.
    execl("/bin/sh", "sh", "-c",
        "test -t 0 && test -t 1 && IFS= read -r line && "
        "printf 'reply %s\\n' \"$line\"", (char *)NULL);
    return 1;
}

int
main(void)
{
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(master >= 0);
    CHECK(grantpt(master) == 0);
    CHECK(unlockpt(master) == 0);
    char *name = ptsname(master);
    CHECK(name != NULL && strncmp(name, "/dev/pts/", 9) == 0 && name[9] != '\0');
    int slave = open(name, O_RDWR | O_NOCTTY);
    CHECK(slave >= 0);
    struct winsize size = { .ws_row = 31, .ws_col = 103 }, actual = {0};
    CHECK(ioctl(master, TIOCSWINSZ, &size) == 0);
    CHECK(ioctl(slave, TIOCGWINSZ, &actual) == 0);
    CHECK(actual.ws_row == 31 && actual.ws_col == 103);

    struct termios canonical;
    CHECK(tcgetattr(slave, &canonical) == 0);
    canonical.c_iflag = (canonical.c_iflag & ~(INLCR | IGNCR)) | ICRNL;
    canonical.c_oflag |= OPOST | ONLCR;
    canonical.c_lflag |= ICANON | ECHO;
    CHECK(tcsetattr(slave, TCSANOW, &canonical) == 0);
    CHECK(ready(master, POLLOUT, 0) == 1 && ready(slave, POLLOUT, 0) == 1);
    CHECK(write(master, "ab", 2) == 2);
    CHECK(ready(slave, POLLIN, 0) == 0 && expect(master, "ab", 2));
    CHECK(write(master, "\r", 1) == 1);
    CHECK(expect(slave, "ab\n", 3) && expect(master, "\r\n", 2));

    struct termios raw = canonical;
    cfmakeraw(&raw);
    CHECK(tcsetattr(slave, TCSANOW, &raw) == 0);
    const unsigned char binary[] = { 0, 3, 13, 10, 127, 255 };
    CHECK(write(master, binary, sizeof(binary)) == sizeof(binary));
    CHECK(expect(slave, binary, sizeof(binary)) && ready(master, POLLIN, 0) == 0);
    CHECK(write(slave, binary, sizeof(binary)) == sizeof(binary));
    CHECK(expect(master, binary, sizeof(binary)));

    canonical.c_lflag &= ~(ECHO | ECHONL);
    CHECK(tcsetattr(slave, TCSANOW, &canonical) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0)
        _exit(shell(master, slave));
    CHECK(close(slave) == 0);
    const char input[] = "guest input\n", reply[] = "reply guest input\r\n";
    CHECK(write(master, input, sizeof(input) - 1) == sizeof(input) - 1);
    CHECK(expect(master, reply, sizeof(reply) - 1));
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(close(master) == 0);
    puts("pty probe passed");
    return 0;
}
