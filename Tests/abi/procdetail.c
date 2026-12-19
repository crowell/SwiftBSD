// FreeBSD 15.2 kern.proc selectors, including their different PID conventions.
#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "procdetail line %d (%s), errno %d\n", __LINE__, #expr, errno); \
    return 1; } } while (0)

static int
query(int which, int id, void *out, size_t *len)
{
    int mib[] = {CTL_KERN, KERN_PROC, which, id};
    return sysctl(mib, 4, out, len, NULL, 0);
}

static int
descriptors(void)
{
    int count;
    size_t length = sizeof(count);
    if (query(KERN_PROC_NFDS, 0, &count, &length) || length != sizeof(count))
        return -1;
    return count;
}

static int
child(pid_t parent, gid_t *expected, size_t size)
{
    gid_t groups[32];
    unsigned short mode;
    unsigned long ps;
    size_t n;

    CHECK(umask(0027) == 0073);
    n = sizeof(mode);
    CHECK(query(KERN_PROC_UMASK, parent, &mode, &n) == 0 && mode == 0073);
    CHECK(setuid(65534) == 0);
    CHECK(query(KERN_PROC_UMASK, parent, &mode, &n) == -1 && errno == EPERM);
    n = sizeof(ps);
    CHECK(query(KERN_PROC_PS_STRINGS, parent, &ps, &n) == -1 && errno == EPERM);
    n = sizeof(groups);
    CHECK(query(KERN_PROC_GROUPS, parent, groups, &n) == 0 && n == size);
    CHECK(memcmp(groups, expected, n) == 0);
    n = sizeof(mode);
    CHECK(query(KERN_PROC_UMASK, 0, &mode, &n) == 0 && mode == 0027);
    return 0;
}

int
main(void)
{
    gid_t actual[32], expected[21];
    unsigned short mode;
    unsigned long ps, address;
    char vector[48];
    size_t n;
    int value, status;
    long tid;
    pid_t self = getpid();

    CHECK(thr_self(&tid) == 0);
    CHECK(query(KERN_PROC_NFDS, self, &value, &(size_t){sizeof(value)}) == -1 && errno == EINVAL);
    int count = descriptors();
    CHECK(count >= 3);
    int fd = dup(STDIN_FILENO);
    CHECK(fd >= 0 && descriptors() == count + 1);
    CHECK(close(fd) == 0 && descriptors() == count);

    expected[0] = getegid();
    for (int i = 1; i <= 20; i++)
        expected[i] = 500 + i;
    CHECK(setgroups(20, expected + 1) == 0);
    CHECK(query(KERN_PROC_GROUPS, -1, NULL, &n) == 0 && n == sizeof(expected));
    CHECK(query(KERN_PROC_GROUPS, self, actual, &n) == 0 && n == sizeof(expected));
    CHECK(memcmp(actual, expected, n) == 0);
    memset(actual, 0, sizeof(actual));
    n = 7;
    CHECK(query(KERN_PROC_GROUPS, tid, actual, &n) == -1 && errno == ENOMEM);
    CHECK(n == 7 && memcmp(actual, expected, n) == 0);

    umask(0073);
    n = sizeof(mode);
    CHECK(query(KERN_PROC_UMASK, 0, &mode, &n) == 0 && n == 2 && mode == 0073);
    CHECK(query(KERN_PROC_UMASK, self, &mode, &n) == 0 && mode == 0073);
    CHECK(query(KERN_PROC_UMASK, -1, &mode, &n) == -1 && errno == ESRCH);
    n = sizeof(vector);
    CHECK(query(KERN_PROC_SV_NAME, self, vector, &n) == 0 && n == sizeof("FreeBSD ELF64"));
    CHECK(memcmp(vector, "FreeBSD ELF64", n) == 0);
    int addr[] = {CTL_KERN, KERN_PS_STRINGS};
    n = sizeof(address);
    CHECK(sysctl(addr, 2, &address, &n, NULL, 0) == 0 && n == sizeof(address));
    CHECK(query(KERN_PROC_PS_STRINGS, self, &ps, &n) == 0 && n == sizeof(ps) && ps == address);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_UMASK, 0, 0};
    CHECK(sysctl(mib, 3, NULL, &n, NULL, 0) == -1 && errno == EINVAL);
    CHECK(sysctl(mib, 5, NULL, &n, NULL, 0) == -1 && errno == EINVAL);
    CHECK(sysctl(mib, 4, NULL, NULL, &mode, sizeof(mode)) == -1 && errno == EPERM);

    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0)
        _exit(child(self, expected, sizeof(expected)));
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(setgroups(0, NULL) == 0);
    n = sizeof(actual);
    CHECK(query(KERN_PROC_GROUPS, -1, actual, &n) == 0 && n == sizeof(gid_t) && actual[0] == getegid());

    CHECK(cap_enter() == 0);
    CHECK(descriptors() == count);
    CHECK(query(KERN_PROC_GROUPS, -1, actual, &n) == -1 && errno == ECAPMODE);
    CHECK(query(KERN_PROC_NFDS, self, &value, &(size_t){sizeof(value)}) == -1 && errno == EINVAL);
    mib[2] = KERN_PROC_NFDS;
    CHECK(sysctl(mib, 3, NULL, &n, NULL, 0) == -1 && errno == EINVAL);
    CHECK(sysctl(mib, 5, NULL, &n, NULL, 0) == -1 && errno == EINVAL);
    puts("procdetail probe passed");
    return 0;
}
