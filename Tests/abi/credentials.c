// Exercise the release libc wrappers in a disposable, initially root process.
#include <errno.h>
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

int
main(void)
{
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
