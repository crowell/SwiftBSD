#include <sys/types.h>
#include <sys/param.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "fhlink line %d: %s, errno %d\n", __LINE__, #expr, errno); \
    return 1; \
} } while (0)

int
main(void)
{
    char dir[] = "/tmp/fhlink.XXXXXX", bytes[8];
    struct stat a, b;
    struct statfs volume;
    fhandle_t file, other, target;
    CHECK(mkdtemp(dir) && chdir(dir) == 0 && mkdir("sub", 0700) == 0);
    int d = open("sub", O_RDONLY | O_DIRECTORY);
    int f = open("file", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(d >= 0 && f >= 0 && write(f, "one", 3) == 3);
    CHECK(getfh("file", &file) == 0 && fstat(f, &a) == 0);
    CHECK(fhstatfs(&file, &volume) == 0);
    CHECK(memcmp(&file.fh_fsid, &volume.f_fsid, sizeof(fsid_t)) == 0);
    CHECK(getfh("sub", &other) == 0 && fhlink(&other, "bad") == -1 && errno == EPERM);
    CHECK(fhlinkat(&file, -1, "bad") == -1 && errno == EBADF);
    CHECK(fhlink(&file, "alias") == 0);
    CHECK(fhlink(&file, "alias") == -1 && errno == EEXIST);
    CHECK(fhlinkat(&file, d, "first") == 0 && unlink("file") == 0);
    CHECK(fhstat(&file, &b) == 0 && b.st_nlink == 2 && b.st_ino == a.st_ino);
    CHECK(getfhat(d, "first", &other, 0) == 0);
    CHECK(memcmp(&file, &other, sizeof(file)) == 0);
    CHECK(fhlink(&file, "again") == 0 && unlink("alias") == 0);
    CHECK(rename("again", "sub/first") == 0 && stat("again", &b) == 0 && b.st_nlink == 2);
    int g = fhopen(&file, O_RDWR);
    CHECK(g >= 0 && pwrite(g, "T", 1, 0) == 1 && close(g) == 0);
    CHECK(pread(f, bytes, 3, 0) == 3 && memcmp(bytes, "Tne", 3) == 0);
    CHECK(linkat(f, "", d, "fd", AT_EMPTY_PATH) == 0 && unlinkat(d, "fd", 0) == 0);
    CHECK(symlink("again", "sym") == 0 && lgetfh("sym", &target) == 0);
    CHECK(fhlink(&target, "sym2") == 0 && lstat("sym2", &b) == 0 && S_ISLNK(b.st_mode));
    CHECK(linkat(AT_FDCWD, "sym", d, "symlink", 0) == 0);
    CHECK(fstatat(d, "symlink", &b, AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(b.st_mode));
    CHECK(link("sym", "follow") == 0 && lstat("follow", &b) == 0 && b.st_ino == a.st_ino);
    CHECK(unlink("sym") == 0 && unlink("sym2") == 0 && unlinkat(d, "symlink", 0) == 0);
    CHECK(rename("follow", "moved") == 0 && unlink("again") == 0 && unlink("moved") == 0);

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(setuid(65534) == 0);
        CHECK(fhlink(&file, "denied") == -1 && errno == EPERM);
        CHECK(fhlinkat(&file, d, "denied") == -1 && errno == EPERM);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(unlinkat(d, "first", 0) == 0 && fstat(f, &b) == 0 && b.st_nlink == 0);
    CHECK(close(f) == 0 && close(d) == 0);
    f = open("file", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(f >= 0 && fhlink(&file, "stale") == -1 && (errno == ESTALE || errno == EINVAL));
    CHECK(close(f) == 0 && unlink("file") == 0 && rmdir("sub") == 0);
    CHECK(chdir("/") == 0 && rmdir(dir) == 0);
    puts("fhlink probe passed");
    return 0;
}
