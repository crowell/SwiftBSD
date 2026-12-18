// Exercise native libc APIs and verify rejected operations have no side effects.
#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/select.h>
#include <poll.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "capsicum line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define DENY(call, error) CHECK((call) == -1 && errno == (error))

int
main(void)
{
    cap_rights_t r, got;
    struct stat st;
    unsigned int mode = 9;
    CHECK(cap_getmode(&mode) == 0 && mode == 0);
    DENY(cap_getmode(NULL), EFAULT);
    int fd = open("/tmp/cap-check", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && write(fd, "abc", 3) == 3 && lseek(fd, 0, SEEK_SET) == 0);
    CHECK(unlink("/tmp/cap-check") == 0);
    CHECK(cap_rights_get(fd, &got) == 0 && cap_rights_is_valid(&got));
    CHECK(cap_rights_is_set(&got, CAP_READ, CAP_WRITE, CAP_IOCTL, CAP_FCNTL));
    DENY(syscall(SYS___cap_rights_get, 1, fd, &got), EINVAL);
    DENY(cap_rights_get(-1, &got), EBADF);
    DENY(cap_rights_get(fd, NULL), EFAULT);
    DENY(cap_rights_limit(fd, NULL), EFAULT);
    memset(&got, 0, sizeof(got));
    DENY(cap_rights_limit(fd, &got), EINVAL);

    int before = dup(fd);
    CHECK(before >= 0);
    cap_rights_init(&r, CAP_READ, CAP_FSTAT);
    CHECK(cap_rights_limit(fd, &r) == 0 && cap_rights_get(fd, &got) == 0);
    CHECK(memcmp(&r, &got, sizeof(r)) == 0);
    CHECK(cap_rights_limit(fd, &r) == 0);
    cap_rights_set(&r, CAP_WRITE);
    DENY(cap_rights_limit(fd, &r), ENOTCAPABLE);
    DENY(write(fd, "x", 1), ENOTCAPABLE);
    DENY(ftruncate(fd, 0), ENOTCAPABLE);
    DENY(fchmod(fd, 0), ENOTCAPABLE);
    DENY(lseek(fd, 0, SEEK_SET), ENOTCAPABLE);
    char buf[4] = {};
    DENY(pread(fd, buf, 1, 0), ENOTCAPABLE);
    CHECK(mmap(NULL, 4096, PROT_READ, MAP_PRIVATE, fd, 0) == MAP_FAILED && errno == ENOTCAPABLE);
    CHECK(fstat(fd, &st) == 0 && st.st_size == 3 && (st.st_mode & 0600) == 0600);
    CHECK(read(fd, buf, 3) == 3 && strcmp(buf, "abc") == 0);
    CHECK(write(before, "d", 1) == 1);
    int after = dup(fd);
    CHECK(after >= 0);
    DENY(write(after, "x", 1), ENOTCAPABLE);
    CHECK(cap_rights_limit(after, cap_rights_init(&r)) == 0);
    DENY(fstat(after, &st), ENOTCAPABLE);
    CHECK(fstat(fd, &st) == 0 && st.st_size == 4);
    struct pollfd pollfd = { .fd = after, .events = POLLIN };
    CHECK(poll(&pollfd, 1, 0) == 1 && pollfd.revents == POLLNVAL);
    fd_set fds;
    FD_ZERO(&fds);
    FD_SET(after, &fds);
    struct timeval tv = {0, 0};
    DENY(select(after + 1, &fds, NULL, NULL, &tv), ENOTCAPABLE);

    uint32_t flags = 1;
    CHECK(cap_fcntls_get(fd, &flags) == 0 && flags == 0);
    DENY(cap_fcntls_limit(fd, CAP_FCNTL_GETFL), ENOTCAPABLE);
    DENY(fcntl(fd, F_GETFL), ENOTCAPABLE);
    CHECK(fcntl(fd, F_GETFD) >= 0);
    CHECK(cap_fcntls_get(before, &flags) == 0 && flags == CAP_FCNTL_ALL);
    DENY(cap_fcntls_limit(before, 1), EINVAL);
    CHECK(cap_fcntls_limit(before, CAP_FCNTL_GETFL) == 0);
    CHECK(fcntl(before, F_GETFL) >= 0);
    DENY(fcntl(before, F_SETFL, O_NONBLOCK), ENOTCAPABLE);
    DENY(cap_fcntls_limit(before, CAP_FCNTL_ALL), ENOTCAPABLE);
    CHECK(cap_ioctls_get(fd, NULL, 0) == 0);
    int p[2], n;
    unsigned long allow[] = {FIONREAD, FIONBIO}, out[2] = {};
    CHECK(pipe(p) == 0 && write(p[1], "z", 1) == 1);
    CHECK(cap_ioctls_get(p[0], out, 2) == CAP_IOCTLS_ALL);
    DENY(cap_ioctls_limit(p[0], allow, 257), EINVAL);
    DENY(cap_ioctls_limit(p[0], NULL, 1), EFAULT);
    CHECK(cap_ioctls_limit(p[0], allow, 2) == 0);
    CHECK(cap_ioctls_get(p[0], out, 1) == 2 && out[0] == allow[0] && out[1] == 0);
    int copy = dup(p[0]);
    CHECK(copy >= 0 && cap_ioctls_limit(p[0], allow, 1) == 0);
    CHECK(cap_ioctls_get(copy, out, 2) == 2 && out[1] == FIONBIO);
    for (int i = 0; i < 96; ++i) {
        CHECK(dup2(copy, after) == after);
        CHECK(cap_ioctls_limit(after, allow, 1) == 0);
        CHECK(cap_ioctls_get(after, out, 2) == 1);
        CHECK(cap_ioctls_get(copy, NULL, 0) == 2);
    }
    CHECK(close(after) == 0);
    CHECK(ioctl(p[0], FIONREAD, &n) == 0 && n == 1);
    DENY(ioctl(p[0], FIONBIO, &n), ENOTCAPABLE);
    DENY(cap_ioctls_limit(p[0], allow, 2), ENOTCAPABLE);
    CHECK(cap_ioctls_limit(p[0], NULL, 0) == 0);
    DENY(ioctl(p[0], FIONREAD, &n), ENOTCAPABLE);

    int dir = open("/etc", O_RDONLY | O_DIRECTORY);
    CHECK(dir >= 0 && cap_rights_limit(dir, cap_rights_init(&r, CAP_LOOKUP, CAP_READ, CAP_FSTAT)) == 0);
    int file = openat(dir, "passwd", O_RDONLY);
    CHECK(file >= 0 && cap_rights_get(file, &got) == 0);
    CHECK(memcmp(&r, &got, sizeof(r)) == 0 && close(file) == 0);
    DENY(openat(dir, "../bin/sh", O_RDONLY), ENOTCAPABLE);
    DENY(openat(dir, "passwd", O_WRONLY), ENOTCAPABLE);
    DENY(openat(dir, "new", O_RDWR|O_CREAT, 0600), ENOTCAPABLE);

    // KERN_HOSTNAME carries CTLFLAG_CAPRD. syslogd refreshes it on HUP
    // after entering capability mode, without gaining a write grant.
    char host[256], current[256];
    CHECK(gethostname(host, sizeof(host)) == 0);
    CHECK(cap_enter() == 0 && cap_enter() == 0);
    CHECK(gethostname(current, sizeof(current)) == 0 && strcmp(host, current) == 0);
    DENY(sethostname(current, strlen(current)), ECAPMODE);
    CHECK(cap_getmode(&mode) == 0 && mode == 1);
    DENY(open("/etc/passwd", O_RDONLY), ECAPMODE);
    DENY(chdir("/"), ECAPMODE);
    DENY(syscall(SYS_open, "/etc/passwd", O_RDONLY, 0), ECAPMODE);
    DENY(openat(AT_FDCWD, "passwd", O_RDONLY), ECAPMODE);
    DENY(openat(dir, "/etc/passwd", O_RDONLY), ENOTCAPABLE);
    CHECK(fstatat(dir, "passwd", &st, 0) == 0);
    file = openat(dir, "passwd", O_RDONLY);
    CHECK(file >= 0 && read(file, buf, 1) == 1 && close(file) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(cap_getmode(&mode) == 0 && mode == 1);
        DENY(write(fd, "x", 1), ENOTCAPABLE);
        CHECK(ioctl(copy, FIONREAD, &n) == 0 && n == 1);
        CHECK(cap_ioctls_limit(copy, NULL, 0) == 0);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(ioctl(copy, FIONREAD, &n) == 0 && n == 1);
    puts("capsicum probe passed");
    return 0;
}
