// Run with FreeBSD libc in a disposable guest. All names live in tmpfs.
#include <sys/stat.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do {                                               \
    errno = 0;                                                         \
    if (!(expr)) {                                                     \
        fprintf(stderr, "symlinks line %d failed (%s), errno %d\n",    \
            __LINE__, #expr, errno);                                   \
        return 1;                                                      \
    }                                                                  \
} while (0)

int
main(void)
{
    struct stat st, link;
    char buf[1025];
    int dir, fd;

    umask(0027);
    CHECK(mkdir("/tmp/links", 0700) == 0);
    dir = open("/tmp/links", O_RDONLY | O_DIRECTORY);
    CHECK(dir >= 0);
    CHECK(symlinkat("target", -1, "name") == -1 && errno == EBADF);
    CHECK(symlinkat("target", dir, "name") == 0);
    CHECK(symlinkat("other", dir, "name") == -1 && errno == EEXIST);
    CHECK(lstat("/tmp/links/name", &link) == 0 && S_ISLNK(link.st_mode));
    CHECK(link.st_size == 6 && (link.st_mode & 0777) == 0750);
    CHECK(stat("/tmp/links/name", &st) == -1 && errno == ENOENT);
    memset(buf, '!', sizeof(buf));
    CHECK(readlinkat(dir, "name", buf, 3) == 3 && memcmp(buf, "tar!", 4) == 0);
    CHECK(openat(dir, "name", O_RDONLY | O_NOFOLLOW) == -1 && errno == EMLINK);
    CHECK(openat(dir, "name", O_CREAT | O_EXCL, 0600) == -1 && errno == EEXIST);
    fd = openat(dir, "name", O_CREAT | O_RDWR, 0600);
    CHECK(fd >= 0 && write(fd, "ok", 2) == 2 && close(fd) == 0);
    CHECK(fstatat(dir, "target", &st, 0) == 0 && st.st_size == 2 && st.st_ino != link.st_ino);
    CHECK(symlink("/tmp/links", "/tmp/alias") == 0);
    fd = open("/tmp/alias/name", O_RDONLY);
    CHECK(fd >= 0 && read(fd, buf, 2) == 2 && memcmp(buf, "ok", 2) == 0);
    CHECK(renameat(dir, "name", dir, "moved") == 0);
    CHECK(readlink("/tmp/alias/moved", buf, sizeof(buf)) == 6 && memcmp(buf, "target", 6) == 0);
    CHECK(unlink("/tmp/alias/moved") == 0 && unlink("/tmp/alias") == 0);
    CHECK(fstatat(dir, "target", &st, 0) == 0 && st.st_size == 2 && close(fd) == 0);
    CHECK(readlinkat(dir, "target", buf, sizeof(buf)) == -1 && errno == EINVAL);
    CHECK(symlinkat("loop", dir, "loop") == 0);
    CHECK(openat(dir, "loop", O_RDONLY) == -1 && errno == ELOOP);
    CHECK(unlinkat(dir, "loop", 0) == 0);
    CHECK(symlinkat("", dir, "empty") == 0);
    CHECK(openat(dir, "empty", O_RDONLY) == -1 && errno == ENOENT);
    CHECK(unlinkat(dir, "empty", 0) == 0);
    memset(buf, 'x', sizeof(buf) - 1);
    buf[1024] = 0;
    CHECK(symlinkat(buf, dir, "long") == -1 && errno == ENAMETOOLONG);
    buf[1023] = 0;
    CHECK(symlinkat(buf, dir, "long") == 0);
    CHECK(openat(dir, "long/file", O_RDONLY) == -1 && errno == ENAMETOOLONG);
    CHECK(unlinkat(dir, "long", 0) == 0 && unlinkat(dir, "target", 0) == 0);
    CHECK(close(dir) == 0 && rmdir("/tmp/links") == 0);
    puts("symlinks probe passed");
    return 0;
}
