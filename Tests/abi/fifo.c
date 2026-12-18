#include <sys/types.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/ioctl.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "fifo line %d: %s, errno %d\n", __LINE__, #expr, errno); \
    return 1; \
} } while (0)

static int
ready(int fd, short events)
{
    struct pollfd p = {fd, events, 0};
    return poll(&p, 1, 0) >= 0 ? p.revents : -1;
}

int
main(void)
{
    char path[] = "/tmp/fifo.XXXXXX", data[8];
    struct stat st;
    int status, count;
    CHECK(mkdtemp(path) != NULL && chdir(path) == 0);
    int dir = open(".", O_RDONLY | O_DIRECTORY);
    CHECK(dir >= 0 && signal(SIGPIPE, SIG_IGN) != SIG_ERR);
    umask(0027);
    CHECK(mknodat(dir, "device", S_IFCHR | 0666, (dev_t)-1) == -1 && errno == EINVAL);
    CHECK(mknodat(dir, "device", S_IFREG | 0666, 0) == -1 && errno == EINVAL);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0)
        _exit(setuid(65534) || mknodat(dir, "device", S_IFCHR, (dev_t)-1) != -1 || errno != EPERM);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    for (int i = 0; i < 2; ++i) {
        mode_t type = i ? S_IFBLK : S_IFCHR;
        dev_t number = 0x123456789abcULL + i;
        CHECK(mknodat(dir, "device", type | 06777, number) == 0);
        CHECK(mknod("device", type, 0) == -1 && errno == EEXIST);
        CHECK(link("device", "alias") == 0 && unlink("device") == 0);
        CHECK(open("alias", O_RDONLY | O_NONBLOCK) == -1 && errno == EOPNOTSUPP);
        CHECK(truncate("alias", 1) == 0 && stat("alias", &st) == 0);
        CHECK(st.st_mode == (type | 06750) && st.st_rdev == number && st.st_size == 0);
        CHECK(unlink("alias") == 0);
    }
    CHECK(unlink("/") == -1 && errno == EISDIR);
    CHECK(rmdir("/") == -1 && errno == EISDIR);
    CHECK(mkfifo("queue", 0666) == 0);
    CHECK(stat("queue", &st) == 0 && S_ISFIFO(st.st_mode) && (st.st_mode & 0777) == 0640);
    CHECK(mkfifoat(dir, "queue", 0600) == -1 && errno == EEXIST);
    CHECK(mkfifoat(-1, "other", 0600) == -1 && errno == EBADF);
    CHECK(mkfifoat(dir, "other", 0600) == 0 && unlink("other") == 0);
    CHECK(syscall(SYS_mknodat, dir, "other", S_IFIFO | 0600, (dev_t)1) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_mknodat, dir, "other", S_IFIFO | 0600, (dev_t)0) == 0);
    CHECK(stat("other", &st) == 0 && S_ISFIFO(st.st_mode) && unlink("other") == 0);
    CHECK(open("queue", O_WRONLY | O_NONBLOCK) == -1 && errno == ENXIO);
    int r = openat(dir, "queue", O_RDONLY | O_NONBLOCK);
    CHECK(r >= 0 && fstat(r, &st) == 0 && S_ISFIFO(st.st_mode));
    CHECK(ready(r, POLLIN) == 0);
    int w = open("queue", O_WRONLY | O_NONBLOCK);
    CHECK(w >= 0 && (ready(w, POLLOUT) & POLLOUT) != 0);
    CHECK(read(r, data, 1) == -1 && errno == EAGAIN);
    CHECK(lseek(w, 0, SEEK_CUR) == -1 && errno == ESPIPE);
    struct iovec out[] = {{"ab", 2}, {"cd", 2}};
    struct iovec in[] = {{data, 1}, {data + 1, 6}};
    CHECK(writev(w, out, 2) == 4 && ready(r, POLLIN) == POLLIN);
    CHECK(ioctl(r, FIONREAD, &count) == 0 && count == 4);
    CHECK(readv(r, in, 2) == 4 && memcmp(data, "abcd", 4) == 0);
    int alias = dup(w);
    CHECK(alias >= 0 && close(w) == 0 && ready(r, POLLIN) == 0);
    CHECK(close(alias) == 0 && (ready(r, POLLIN) & POLLHUP) != 0);
    CHECK(read(r, data, 1) == 0);
    w = open("queue", O_WRONLY | O_NONBLOCK);
    CHECK(w >= 0 && ready(r, POLLIN) == 0);
    CHECK(close(r) == 0 && write(w, "x", 1) == -1 && errno == EPIPE);
    CHECK(close(w) == 0);

    // Each direction waits for a peer. The writer may exit before the
    // sleeping reader resumes, but queued bytes must remain available.
    for (int turn = 0; turn < 2; ++turn) {
        pid_t child = fork();
        CHECK(child >= 0);
        if (child == 0) {
            if (turn == 0)
                usleep(20000);
            int fd = openat(dir, "queue", O_WRONLY);
            _exit(fd >= 0 && write(fd, "ok", 2) == 2 && close(fd) == 0 ? 0 : 1);
        }
        if (turn == 1)
            usleep(20000);
        r = open("queue", O_RDONLY);
        CHECK(r >= 0 && read(r, data, 2) == 2 && memcmp(data, "ok", 2) == 0);
        CHECK(waitpid(child, &status, 0) == child && status == 0);
        CHECK(read(r, data, 1) == 0 && close(r) == 0);
    }
    int both = open("queue", O_RDWR);
    CHECK(both >= 0 && write(both, "z", 1) == 1);
    CHECK(unlink("queue") == 0 && mkfifo("queue", 0600) == 0);
    CHECK(open("queue", O_WRONLY | O_NONBLOCK) == -1 && errno == ENXIO);
    CHECK(read(both, data, 1) == 1 && data[0] == 'z' && close(both) == 0);
    CHECK(unlink("queue") == 0 && close(dir) == 0 && chdir("/") == 0 && rmdir(path) == 0);
    puts("fifo probe passed");
    return 0;
}
