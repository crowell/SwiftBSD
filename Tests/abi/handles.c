// FreeBSD 15.2 LP64 file handles are opaque to callers, including the fid.
#include <sys/types.h>
#include <sys/param.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

_Static_assert(sizeof(fhandle_t) == 28, "FreeBSD fhandle_t");

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "handles line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    fhandle_t file, link, other, directory;
    struct stat sb, bypath;
    struct statfs volume;
    char bytes[64], target[64];
    CHECK(getfh("/bin/sh", &file) == 0 && stat("/bin/sh", &bypath) == 0);
    CHECK(fhstat(&file, &sb) == 0 && S_ISREG(sb.st_mode));
    CHECK(sb.st_dev == bypath.st_dev && sb.st_ino == bypath.st_ino);
    CHECK(fhstatfs(&file, &volume) == 0);
    CHECK(memcmp(&file.fh_fsid, &volume.f_fsid, sizeof(fsid_t)) == 0);
    CHECK(fhreadlink(&file, bytes, sizeof(bytes)) == -1 && errno == EINVAL);
    CHECK(fhopen(&file, O_CREAT | O_RDONLY) == -1 && errno == EINVAL);
    int fd = fhopen(&file, O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0 && (fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0);
    CHECK(read(fd, bytes, 4) == 4 && memcmp(bytes, "\177ELF", 4) == 0);
    CHECK(close(fd) == 0);
    CHECK(getfh("/bin", &directory) == 0);
    fd = fhopen(&directory, O_RDONLY | O_DIRECTORY);
    CHECK(fd >= 0 && getfhat(fd, "sh", &other, 0) == 0);
    CHECK(memcmp(&file, &other, sizeof(file)) == 0);
    CHECK(getfhat(fd, "missing-file", &other, 0) == -1 && errno == ENOENT);
    CHECK(getfhat(fd, "sh", &other, AT_EMPTY_PATH) == -1 && errno == EINVAL);
    CHECK(close(fd) == 0);

    const char *path = "/usr/lib/libm.so";
    int n = readlink(path, target, sizeof(target));
    CHECK(n > 4 && lgetfh(path, &link) == 0 && fhstat(&link, &sb) == 0);
    CHECK(S_ISLNK(sb.st_mode));
    CHECK(getfhat(AT_FDCWD, path, &other, AT_SYMLINK_NOFOLLOW) == 0);
    CHECK(memcmp(&link, &other, sizeof(link)) == 0);
    CHECK(getfh(path, &other) == 0 && fhstat(&other, &sb) == 0 && S_ISREG(sb.st_mode));
    CHECK(fhreadlink(&link, bytes, 4) == 4 && memcmp(bytes, target, 4) == 0);
    CHECK(fhreadlink(&link, bytes, sizeof(bytes)) == n && memcmp(bytes, target, n) == 0);
    memset(&other, 0, sizeof(other));
    CHECK(fhstat(&other, &sb) == -1 && errno == ESTALE);
    CHECK(fhstatfs(&other, &volume) == -1 && errno == ESTALE);
    CHECK(fhopen(&other, O_RDONLY) == -1 && errno == ESTALE);
    CHECK(fhreadlink(&other, bytes, sizeof(bytes)) == -1 && errno == ESTALE);

    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(setuid(65534) == 0);
        CHECK(getfh("/bin/sh", &other) == -1 && errno == EPERM);
        CHECK(fhstat(&file, &sb) == -1 && errno == EPERM);
        CHECK(fhstatfs(&file, &volume) == -1 && errno == EPERM);
        CHECK(fhopen(&file, O_RDONLY) == -1 && errno == EPERM);
        CHECK(fhreadlink(&link, bytes, sizeof(bytes)) == -1 && errno == EPERM);
        _exit(0);
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    puts("handles probe passed");
    return 0;
}
