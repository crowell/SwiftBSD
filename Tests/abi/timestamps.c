// FreeBSD LP64 libc wrappers, including the two different UTIME_OMIT paths.
#include <sys/stat.h>
#include <sys/time.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do {                                                \
    errno = 0;                                                          \
    if (!(expr)) {                                                      \
        fprintf(stderr, "timestamps line %d failed (%s), errno %d\n",   \
            __LINE__, #expr, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    const char *dir = "/tmp/stamps", *link = "/tmp/stamps/link";
    struct timeval tv[2] = {{10, 123456}, {20, 654321}};
    struct timespec ts[2] = {{30, 123456789}, {40, 987654321}};
    struct stat s;
    int d, f;

    CHECK(mkdir(dir, 0700) == 0);
    d = open(dir, O_DIRECTORY | O_RDONLY);
    CHECK(d >= 0);
    f = openat(d, "file", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(f >= 0 && fstat(f, &s) == 0 && s.st_birthtime > 40);
    CHECK(symlinkat("file", d, "link") == 0);
    CHECK(utimes(link, tv) == 0 && fstat(f, &s) == 0);
    CHECK(s.st_atime == 10 && s.st_atim.tv_nsec == 123456000);
    CHECK(s.st_mtime == 20 && s.st_mtim.tv_nsec == 654321000 && s.st_birthtime == 20);
    CHECK(lutimes(link, tv) == 0 && lstat(link, &s) == 0 && s.st_mtime == 20);
    CHECK(utimensat(d, "link", ts, AT_SYMLINK_NOFOLLOW) == 0);
    CHECK(lstat(link, &s) == 0 && s.st_mtime == 40 && s.st_mtim.tv_nsec == 987654321);
    CHECK(fstat(f, &s) == 0 && s.st_mtime == 20);
    CHECK(futimens(f, ts) == 0 && fstat(f, &s) == 0);
    CHECK(s.st_atime == 30 && s.st_atim.tv_nsec == 123456789 && s.st_birthtime == 20);
    CHECK(futimesat(d, "link", tv) == 0 && fstat(f, &s) == 0 && s.st_mtime == 20);
    CHECK(utimensat(d, "link", ts, AT_RESOLVE_BENEATH) == 0);
    CHECK(utimensat(d, "../stamps/file", ts, AT_RESOLVE_BENEATH) == -1 && errno == ENOTCAPABLE);
    CHECK(symlinkat(link, d, "absolute") == 0);
    CHECK(utimensat(d, "absolute", ts, AT_RESOLVE_BENEATH) == -1 && errno == ENOTCAPABLE);
    CHECK(utimensat(d, "file", ts, 1) == -1 && errno == EINVAL);

    ts[0].tv_nsec = UTIME_OMIT;
    ts[1].tv_nsec = UTIME_NOW;
    CHECK(utimensat(f, "", ts, AT_EMPTY_PATH) == 0);
    CHECK(fstat(f, &s) == 0 && s.st_atime == 30 && s.st_mtime > 40);
    ts[1].tv_nsec = UTIME_OMIT;
    CHECK(futimens(-1, ts) == 0);
    CHECK(utimensat(d, "missing", ts, 0) == -1 && errno == ENOENT);
    ts[1].tv_nsec = 1000000000;
    CHECK(futimens(f, ts) == -1 && errno == EINVAL);
    tv[0].tv_usec = -1;
    CHECK(futimes(f, tv) == -1 && errno == EINVAL);
    tv[0].tv_usec = 0;
    CHECK(futimes(f, tv) == 0 && write(f, "a", 1) == 1);
    CHECK(fstat(f, &s) == 0 && s.st_mtime > 40 && s.st_ctime > 40);
    CHECK(futimes(f, tv) == 0 && ftruncate(f, 0) == 0);
    CHECK(fstat(f, &s) == 0 && s.st_mtime > 40 && s.st_birthtime == 20);
    CHECK(unlinkat(d, "file", 0) == 0 && futimes(f, NULL) == 0);
    CHECK(fstat(f, &s) == 0 && s.st_atime == s.st_mtime && s.st_atim.tv_nsec == s.st_mtim.tv_nsec);
    CHECK(close(f) == 0 && unlink(link) == 0 && unlinkat(d, "absolute", 0) == 0);
    CHECK(close(d) == 0 && rmdir(dir) == 0);
    puts("timestamps probe passed");
    return 0;
}
