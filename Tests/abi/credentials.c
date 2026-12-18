// Exercise the release libc wrappers in a disposable, initially root process.
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do {                                                \
    errno = 0;                                                          \
    if (!(expr)) {                                                      \
        fprintf(stderr, "credentials line %d failed (%s), errno %d\n",  \
            __LINE__, #expr, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static int
user(uid_t r, uid_t e, uid_t s)
{
    uid_t a, b, c;
    return getresuid(&a, &b, &c) == 0 && a == r && b == e && c == s &&
        getuid() == r && geteuid() == e;
}

static int
group(gid_t r, gid_t e, gid_t s)
{
    gid_t a, b, c;
    return getresgid(&a, &b, &c) == 0 && a == r && b == e && c == s &&
        getgid() == r && getegid() == e;
}

// FreeBSD 15 keeps the supplementary set independent of the effective
// GID. A supplementary group grants file access, not setegid privilege.
static int
supplementary(const char *path)
{
    gid_t requested[] = { 71, 29, 13, 29 }, actual[4];
    CHECK(setgroups(4, requested) == 0 && issetugid());
    CHECK(getgroups(0, NULL) == 3 && group(0, 0, 0));
    CHECK(getgroups(2, actual) == -1 && errno == EINVAL);
    CHECK(setegid(29) == 0 && group(0, 29, 0));
    CHECK(getgroups(4, actual) == 3 && actual[0] == 13 && actual[1] == 29 && actual[2] == 71);
    CHECK(setresgid(7, 8, 9) == 0 && seteuid(1001) == 0);
    CHECK(setegid(9) == 0 && group(7, 9, 9));
    CHECK(setegid(7) == 0 && group(7, 7, 9));
    CHECK(setegid(29) == -1 && errno == EPERM && group(7, 7, 9));
    CHECK(setgroups(0, NULL) == -1 && errno == EPERM && getgroups(0, NULL) == 3);
    int fd = open(path, O_RDONLY);
    CHECK(fd >= 0 && close(fd) == 0);
    CHECK(open(path, O_WRONLY) == -1 && errno == EACCES);
    CHECK(seteuid(0) == 0 && setgroups(0, NULL) == 0);
    CHECK(getgroups(0, NULL) == 0 && group(7, 7, 9));
    CHECK(setuid(1001) == 0 && open(path, O_RDONLY) == -1 && errno == EACCES);
    return 0;
}

static int
membership(void)
{
    const char *path = "/tmp/supplementary-access";
    int status, fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && fchown(fd, 0, 29) == 0 && fchmod(fd, 0640) == 0 && close(fd) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0)
        _exit(supplementary(path));
    CHECK(waitpid(child, &status, 0) == child && unlink(path) == 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    return 0;
}

int
main(void)
{
    CHECK(membership() == 0);
    CHECK(user(0, 0, 0) && group(0, 0, 0) && !issetugid());
    CHECK(setreuid(-1, -1) == 0 && setresgid(-1, -1, -1) == 0 && !issetugid());
    CHECK(setresuid(1000, 1000, 0) == 0 && issetugid());
    CHECK(setresgid(20, 21, 22) == -1 && errno == EPERM);
    CHECK(seteuid(0) == 0 && user(1000, 0, 0));
    CHECK(setresgid(20, 21, 22) == 0 && group(20, 21, 22));
    CHECK(setresuid(10, 11, 12) == 0 && user(10, 11, 12));

    // An effective-only ID cannot become real through setre*, but can
    // through setres*. A denied request must leave all three IDs intact.
    CHECK(setreuid(11, 12) == -1 && errno == EPERM && user(10, 11, 12));
    CHECK(setregid(21, 22) == -1 && errno == EPERM && group(20, 21, 22));
    CHECK(setresuid(11, 12, 0) == -1 && errno == EPERM && user(10, 11, 12));
    CHECK(setresgid(21, 22, 0) == -1 && errno == EPERM && group(20, 21, 22));
    CHECK(setresuid(11, 12, 10) == 0 && user(11, 12, 10));
    CHECK(setresgid(21, 22, 20) == 0 && group(21, 22, 20));
    CHECK(setreuid(-1, -1) == 0 && user(11, 12, 12));
    CHECK(setregid(-1, 21) == 0 && group(21, 21, 20));
    CHECK(setregid(21, -1) == 0 && group(21, 21, 21));
    CHECK(setuid(geteuid()) == 0 && user(12, 12, 12));
    CHECK(seteuid(0) == -1 && errno == EPERM);
    CHECK(setegid(20) == -1 && errno == EPERM);
    puts("credentials probe passed");
    return 0;
}
