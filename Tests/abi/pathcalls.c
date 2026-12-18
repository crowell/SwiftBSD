// Descriptor-relative path operations, including a stale name after rename.
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "pathcalls line %d failed (%s), errno %d\n",    \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static int
matches(int dir, const char *name, int fd)
{
    struct stat a, b;
    return (fstatat(dir, name, &a, 0) == 0 && fstat(fd, &b) == 0 &&
        a.st_dev == b.st_dev && a.st_ino == b.st_ino);
}

int
main(void)
{
    const char *root = "/tmp/pathcalls";
    char buf[PATH_MAX], self[PATH_MAX];
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PATHNAME, -1};
    size_t len = 0;
    CHECK(sysctl(mib, 4, NULL, &len, NULL, 0) == 0 && len > 1 && len <= sizeof(self));
    CHECK(sysctl(mib, 4, self, &len, NULL, 0) == 0 && self[0] == '/' && self[len-1] == 0);
    mib[3] = getpid();
    size_t cap = sizeof(buf);
    CHECK(sysctl(mib, 4, buf, &cap, NULL, 0) == 0 && cap == len && !memcmp(buf, self, len));
    cap = 1;
    CHECK(sysctl(mib, 4, buf, &cap, NULL, 0) == -1 && errno == ENOMEM && buf[0] == '/');
    mib[3] = 999999;
    CHECK(sysctl(mib, 4, buf, &cap, NULL, 0) == -1 && errno == ESRCH);
    CHECK(mkdir(root, 0700) == 0);
    int dir = open(root, O_RDONLY | O_DIRECTORY);
    CHECK(dir >= 0 && mkdirat(dir, "sub", 0700) == 0);
    int sub = openat(dir, "sub", O_RDONLY | O_DIRECTORY);
    int a = openat(dir, "a", O_CREAT | O_EXCL | O_RDWR, 0600);
    int b = openat(sub, "b", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(a >= 0 && b >= 0 && sub >= 0);

    CHECK(symlinkat("../a", sub, "link") == 0);

    // FreeBSD cp -Rn opens its destination with O_SEARCH and confines
    // lookups and creates beneath it. A link can stay within the original
    // destination, but must not escape a more restrictive dirfd.
    int dest = open(root, O_DIRECTORY | O_SEARCH);
    struct stat st;
    CHECK(dest >= 0);
    CHECK(fstatat(dest, "sub", &st, AT_RESOLVE_BENEATH | AT_SYMLINK_NOFOLLOW) == 0 &&
        S_ISDIR(st.st_mode));
    int copy = openat(dest, "sub/copy", O_CREAT | O_TRUNC | O_WRONLY | O_RESOLVE_BENEATH, 0600);
    CHECK(copy >= 0 && write(copy, "ok", 2) == 2 && close(copy) == 0);
    CHECK(fstatat(dest, "sub/copy", &st, AT_RESOLVE_BENEATH) == 0 && st.st_size == 2);
    CHECK(faccessat(dest, "sub/copy", R_OK, AT_RESOLVE_BENEATH) == 0);
    CHECK(fchmodat(dest, "sub/copy", 0644, AT_RESOLVE_BENEATH) == 0);
    CHECK(fstatat(dest, "sub/link", &st, AT_RESOLVE_BENEATH) == 0 && S_ISREG(st.st_mode));
    CHECK(fstatat(sub, "link", &st, AT_RESOLVE_BENEATH | AT_SYMLINK_NOFOLLOW) == 0 &&
        S_ISLNK(st.st_mode));
    CHECK(fstatat(sub, "link", &st, AT_RESOLVE_BENEATH) == -1 && errno == ENOTCAPABLE);
    CHECK(faccessat(sub, "../a", R_OK, AT_RESOLVE_BENEATH) == -1 && errno == ENOTCAPABLE);
    CHECK(fchmodat(sub, "../a", 0644, AT_RESOLVE_BENEATH) == -1 && errno == ENOTCAPABLE);
    CHECK(openat(sub, "link", O_WRONLY | O_TRUNC | O_RESOLVE_BENEATH) == -1 &&
        errno == ENOTCAPABLE);
    CHECK(openat(dest, root, O_DIRECTORY | O_RESOLVE_BENEATH) == -1 && errno == ENOTCAPABLE);
    CHECK(symlinkat("/tmp/pathcalls/a", sub, "absolute") == 0);
    CHECK(openat(dest, "sub/absolute", O_RDONLY | O_RESOLVE_BENEATH) == -1 &&
        errno == ENOTCAPABLE);
    CHECK(unlinkat(dest, "sub/absolute", AT_RESOLVE_BENEATH) == 0);
    CHECK(unlinkat(dest, "sub/copy", AT_RESOLVE_BENEATH) == 0 && close(dest) == 0);
    CHECK(syscall(SYS___realpathat, sub, "./link", buf, sizeof(buf), 0) == 0);
    CHECK(strcmp(buf, "/tmp/pathcalls/a") == 0);
    CHECK(syscall(SYS___realpathat, dir, "a", buf, (size_t)1, 0) == -1 && errno == EINVAL);
    CHECK(syscall(SYS___realpathat, dir, "a", buf, (size_t)2, 0) == -1 && errno == ENOMEM);
    CHECK(syscall(SYS___realpathat, dir, "a", buf, sizeof(buf), 1) == -1 && errno == EINVAL);
    CHECK(syscall(SYS___realpathat, a, "a", buf, sizeof(buf), 0) == -1 && errno == ENOTDIR);
    CHECK(funlinkat(sub, "link", a, 0) == -1 && errno == EDEADLK);
    CHECK(unlinkat(sub, "link", 0) == 0);

    CHECK(renameat2(dir, "a", sub, "b", AT_RENAME_NOREPLACE) == -1 && errno == EEXIST);
    CHECK(renameat2(dir, "a", sub, "b", AT_RENAME_NOREPLACE | AT_RENAME_EXCHANGE) == -1 &&
        errno == EINVAL);
    CHECK(matches(dir, "a", a) && matches(sub, "b", b));
    CHECK(renameat2(dir, "a", sub, "c", AT_RENAME_NOREPLACE) == 0);
    CHECK(matches(sub, "c", a));
    // FreeBSD tmpfs supports EXCHANGE, while UFS2 declines that operation.
    if (renameat2(sub, "c", sub, "b", AT_RENAME_EXCHANGE) == 0) {
        CHECK(matches(sub, "b", a) && matches(sub, "c", b));
        CHECK(renameat2(sub, "b", sub, "c", AT_RENAME_EXCHANGE) == 0);
    } else {
        CHECK(errno == EOPNOTSUPP && getenv("STOCK_FREEBSD_TEST") != NULL);
    }
    CHECK(matches(sub, "c", a) && matches(sub, "b", b));
    CHECK(renameat2(dir, "sub", dir, "new", 0) == 0);
    CHECK(syscall(SYS___realpathat, sub, "./c", buf, sizeof(buf), 0) == 0);
    CHECK(strcmp(buf, "/tmp/pathcalls/new/c") == 0);
    CHECK(realpath("/tmp/pathcalls/new/../new/c", buf) != NULL &&
        strcmp(buf, "/tmp/pathcalls/new/c") == 0);

    CHECK(funlinkat(sub, "c", b, 0) == -1 && errno == EDEADLK);
    CHECK(matches(sub, "c", a));
    CHECK(funlinkat(sub, "c", a, AT_RESOLVE_BENEATH) == 0);
    CHECK(funlinkat(sub, "b", b, 0) == 0);
    CHECK(funlinkat(dir, "new", sub, AT_REMOVEDIR) == 0);
    CHECK(close(a) == 0 && close(b) == 0 && close(sub) == 0 && close(dir) == 0);
    CHECK(rmdir(root) == 0);
    puts("pathcalls probe passed");
    return 0;
}
