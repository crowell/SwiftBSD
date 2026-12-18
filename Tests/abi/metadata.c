// Check how path, descriptor and symlink operations share vnode state.
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>
#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "metadata line %d (%s) errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)

int
main(void)
{
    const char *path = "/tmp/metafile", *link = "/tmp/metalink";
    struct stat st;
    int dir = open("/tmp", O_DIRECTORY | O_RDONLY);
    int fd = open(path, O_CREAT | O_RDWR | O_EXCL, 0600);
    CHECK(fd >= 0 && dir >= 0 && symlink("metafile", link) == 0);
    CHECK(pathconf(path, _PC_NAME_MAX) == fpathconf(fd, _PC_NAME_MAX));
    CHECK(lpathconf(link, _PC_NAME_MAX) == 255);
    CHECK(chown(link, 123, 234) == 0 && fstat(fd, &st) == 0);
    CHECK(st.st_uid == 123 && st.st_gid == 234);
    CHECK(lchown(link, 124, 235) == 0 && lstat(link, &st) == 0);
    CHECK(st.st_uid == 124 && st.st_gid == 235);
    CHECK(fchown(fd, 125, -1) == 0 && fstat(fd, &st) == 0);
    CHECK(st.st_uid == 125 && st.st_gid == 234);
    CHECK(fchownat(dir, "metalink", 126, -1, AT_SYMLINK_NOFOLLOW) == 0);
    CHECK(lchmod(link, 0700) == 0 && lstat(link, &st) == 0);
    CHECK(st.st_uid == 126 && (st.st_mode & 0777) == 0700);
    CHECK(fchmodat(dir, "metalink", 0640, 0) == 0 && fstat(fd, &st) == 0);
    CHECK((st.st_mode & 0777) == 0640);
    CHECK(write(fd, "abcd", 4) == 4 && truncate(link, 2) == 0);
    CHECK(fsync(fd) == 0 && fstat(fd, &st) == 0 && st.st_size == 2);
    CHECK(linkat(dir, "metafile", dir, "metaalias", 0) == 0);
    CHECK(chflagsat(dir, "metaalias", UF_NODUMP, 0) == 0);
    CHECK(fstat(fd, &st) == 0 && st.st_nlink == 2 && st.st_flags == UF_NODUMP);
    // An inherited open descriptor alone cannot grant the right to clear
    // another user's flags. The owner (UID 125 above) can change them.
    for (int owner = 0; owner <= 1; ++owner) {
        pid_t child = fork();
        CHECK(child >= 0);
        if (child == 0) {
            CHECK(setuid(owner ? 125 : 65534) == 0);
            if (owner) {
                CHECK(fchflags(fd, 0) == 0);
                CHECK(fstatat(dir, "metaalias", &st, 0) == 0 && st.st_flags == 0);
                CHECK(chflags(path, UF_NODUMP) == 0);
            } else {
                CHECK(chflagsat(dir, "metaalias", 0, 0) == -1 && errno == EPERM);
                CHECK(fchflags(fd, 0) == -1 && errno == EPERM);
            }
            _exit(0);
        }
        int status;
        CHECK(waitpid(child, &status, 0) == child && status == 0);
        CHECK(fstat(fd, &st) == 0 && st.st_flags == UF_NODUMP);
    }
    CHECK(unlinkat(dir, "metaalias", 0) == 0);
    CHECK(lchflags(link, UF_NODUMP) == 0 && lstat(link, &st) == 0 && st.st_flags == UF_NODUMP);
    CHECK(fchflags(fd, 0) == 0 && fstat(fd, &st) == 0 && st.st_flags == 0);
    CHECK(chflagsat(dir, "metalink", 0, AT_SYMLINK_NOFOLLOW) == 0 && lstat(link, &st) == 0);
    CHECK(st.st_flags == 0);
    sync();
    CHECK(close(dir) == 0 && close(fd) == 0 && unlink(link) == 0 && unlink(path) == 0);
    puts("metadata probe passed");
    return 0;
}
