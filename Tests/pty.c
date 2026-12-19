// FreeBSD 15.2 guest PTY test. All communication stays on one local pair.
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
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
foreground(int master, int slave)
{
    CHECK(close(master) == 0);
    CHECK(setsid() == getpid());
    CHECK(ioctl(slave, TIOCSCTTY, NULL) == 0);
    CHECK(tcsetpgrp(slave, getpgrp()) == 0);
    CHECK(tcgetpgrp(slave) == getpgrp());
    return 0;
}

static int
shell(int master, int slave)
{
    CHECK(foreground(master, slave) == 0);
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

static int
open_pair(int *master_fd, int *slave_fd)
{
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(master >= 0);
    CHECK(grantpt(master) == 0);
    CHECK(unlockpt(master) == 0);
    char *name = ptsname(master);
    CHECK(name != NULL && strncmp(name, "/dev/pts/", 9) == 0 && name[9] != '\0');
    int slave = open(name, O_RDWR | O_NOCTTY);
    CHECK(slave >= 0);
    *master_fd = master;
    *slave_fd = slave;
    return 0;
}

static volatile sig_atomic_t caught;

static void
record(int signo)
{
    caught = signo;
}

static int
receive_signals(int master, int slave, int notify)
{
    const int signals[] = { SIGWINCH, SIGINT, SIGHUP };
    const char acknowledgements[] = "WIH";
    struct sigaction action = { .sa_handler = record };
    sigset_t blocked, empty;
    sigemptyset(&action.sa_mask);
    sigemptyset(&blocked);
    sigemptyset(&empty);
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); ++i) {
        CHECK(sigaddset(&blocked, signals[i]) == 0);
        CHECK(sigaction(signals[i], &action, NULL) == 0);
    }
    // Block before advertising readiness. A signal sent before sigsuspend
    // must stay pending until the atomic mask change below.
    CHECK(sigprocmask(SIG_BLOCK, &blocked, NULL) == 0);
    CHECK(foreground(master, slave) == 0);
    int discipline = -1;
    CHECK(ioctl(slave, TIOCGETD, &discipline) == 0 && discipline == TTYDISC);
    struct termios modes;
    CHECK(tcgetattr(slave, &modes) == 0);
    modes.c_lflag |= ISIG;
    modes.c_cc[VINTR] = 3;
    CHECK(tcsetattr(slave, TCSANOW, &modes) == 0);
    CHECK(write(notify, "R", 1) == 1);
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); ++i) {
        caught = 0;
        while (!caught)
            CHECK(sigsuspend(&empty) == -1 && errno == EINTR);
        CHECK(caught == signals[i]);
        CHECK(write(notify, &acknowledgements[i], 1) == 1);
    }
    return 0;
}

static int
generate_signals(int master, int notify)
{
    struct winsize size = { .ws_row = 39, .ws_col = 113 };
    CHECK(expect(notify, "R", 1));
    CHECK(ioctl(master, TIOCSWINSZ, &size) == 0);
    CHECK(expect(notify, "W", 1));
    // Neither an unchanged size nor closing one alias should signal.
    CHECK(ioctl(master, TIOCSWINSZ, &size) == 0);
    int alias = dup(master);
    CHECK(alias >= 0 && close(master) == 0);
    CHECK(write(alias, "\003", 1) == 1);
    CHECK(expect(notify, "I", 1));
    CHECK(close(alias) == 0);
    CHECK(expect(notify, "H", 1));
    return 0;
}

static int
signal_test(void)
{
    int master, slave, notify[2], status;
    CHECK(open_pair(&master, &slave) == 0 && pipe(notify) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        close(notify[0]);
        _exit(receive_signals(master, slave, notify[1]));
    }
    close(notify[1]);
    close(slave);
    int result = generate_signals(master, notify[0]);
    if (result != 0)
        kill(child, SIGKILL);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(close(notify[0]) == 0);
    return result;
}

int
main(void)
{
    int master, slave;
    CHECK(open_pair(&master, &slave) == 0);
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
    // FreeBSD discards pending output on last slave close. Keep our
    // reference until we have read the reply even if the shell exits first.
    const char input[] = "guest input\n", reply[] = "reply guest input\r\n";
    CHECK(write(master, input, sizeof(input) - 1) == sizeof(input) - 1);
    CHECK(expect(master, reply, sizeof(reply) - 1));
    CHECK(close(slave) == 0);
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(close(master) == 0);
    CHECK(signal_test() == 0);
    puts("pty probe passed");
    return 0;
}
