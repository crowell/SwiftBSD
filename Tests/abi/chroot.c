// Each changed root is private to a child. Run as root in a disposable VM.
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "chroot line %d: %s, errno %d\n", __LINE__, #expr, errno); \
    return 1; \
} } while (0)

static int
same(const char *a, const char *b)
{
    struct stat x, y;
    return stat(a, &x) == 0 && stat(b, &y) == 0 &&
        x.st_dev == y.st_dev && x.st_ino == y.st_ino;
}

static int
child(int test, const char *program)
{
    char path[PATH_MAX];
    int fd = open("box", O_DIRECTORY | O_RDONLY);
    CHECK(fd >= 0);
    if (test == 0) {
        CHECK(setuid(1001) == 0);
        CHECK(chroot("/") == -1 && errno == EPERM);
        CHECK(fchroot(fd) == -1 && errno == EPERM);
        CHECK(access("/bin/sh", F_OK) == 0);
        return 0;
    }
    if (test == 1) {
        int image = open(program, O_RDONLY);
        char *args[] = {"chroot-probe", "rooted", NULL};
        char *env[] = {NULL};
        CHECK(image >= 0 && close(fd) == 0 && chroot("box") == 0 && chdir("/sub") == 0);
        fexecve(image, args, env);
        CHECK(0);
    }
    if (test == 4) {
        // The installer media has a read-only root. Run these permission
        // checks against the writable test filesystem on both kernels.
        CHECK(close(fd) == 0 && chroot("box") == 0 && chdir("/") == 0);
        CHECK(mkdir("/usr", 0755) == 0 && mkdir("/etc", 0755) == 0);
        CHECK(mkdir("/root", 0700) == 0 && setuid(65534) == 0);
        CHECK(mkdir("/usr/missing", 0500) == -1 && errno == EACCES);
        CHECK(unlink("/etc") == -1 && (errno == EACCES || errno == EPERM));
        CHECK(unlink("/root/.profile") == -1 && errno == EACCES);
        return 0;
    }
    int outside = open(".", O_RDONLY | O_DIRECTORY);
    CHECK(outside >= 0);
    CHECK((test == 2 ? chroot("box") : fchroot(fd)) == 0);
    // FreeBSD preserves cwd and authority already held via dirfds.
    CHECK(same("box", "/") && same("box/sub", "/sub"));
    CHECK(same("/..", "/") && same("/sub/../../../../sub", "/sub"));
    CHECK(same("/abs", "/sub") && same("/sub/rel", "/sub"));
    CHECK(access("/bin/sh", F_OK) == -1 && errno == ENOENT);
    CHECK(access("/missing", F_OK) == -1 && errno == ENOENT);
    CHECK(realpath("/abs", path) != NULL && strcmp(path, "/sub") == 0);
    CHECK(chdir("/sub") == 0 && getcwd(path, sizeof(path)) != NULL && strcmp(path, "/sub") == 0);
    CHECK(faccessat(outside, "box/sub", F_OK, 0) == 0);
    CHECK(faccessat(outside, "/sub", F_OK, 0) == 0);
    CHECK(fchdir(fd) == 0 && same(".", "/"));
    CHECK(chroot("sub") == -1 && errno == EPERM);
    CHECK(close(outside) == 0 && close(fd) == 0);
    CHECK(chdir("..") == 0 && getcwd(path, sizeof(path)) != NULL && strcmp(path, "/") == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(same("/abs", "/sub") && chroot("/sub") == 0 && chdir("/") == 0);
        CHECK(same("..", "/") && access("/abs", F_OK) == -1 && errno == ENOENT);
        _exit(0);
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0 && same("/abs", "/sub"));
    return 0;
}

int
main(int argc, char **argv)
{
    if (argc == 2 && strcmp(argv[1], "rooted") == 0) {
        CHECK(same(".", "/sub") && same("/", ".."));
        CHECK(access("/bin/sh", F_OK) == -1 && errno == ENOENT);
        return 0;
    }
    char work[] = "/tmp/root.XXXXXX";
    CHECK(mkdtemp(work) != NULL && chdir(work) == 0);
    CHECK(mkdir("box", 0755) == 0 && mkdir("box/sub", 0755) == 0);
    CHECK(symlink("/sub", "box/abs") == 0 && symlink("../../sub", "box/sub/rel") == 0);
    CHECK(symlink("/bin/sh", "box/missing") == 0);
    CHECK(chroot("absent") == -1 && errno == ENOENT);
    CHECK(chroot("/bin/sh") == -1 && errno == ENOTDIR);
    CHECK(fchroot(-1) == -1 && errno == EBADF);
    int file = open("/bin/sh", O_RDONLY);
    CHECK(file >= 0 && fchroot(file) == -1 && errno == ENOTDIR && close(file) == 0);
    for (int test = 0; test < 5; ++test) {
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (pid == 0)
            _exit(child(test, argv[0]));
        int status;
        CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    }
    CHECK(unlink("box/sub/rel") == 0 && unlink("box/abs") == 0 && unlink("box/missing") == 0);
    CHECK(rmdir("box/usr") == 0 && rmdir("box/etc") == 0 && rmdir("box/root") == 0);
    CHECK(rmdir("box/sub") == 0 && rmdir("box") == 0 && chdir("/") == 0 && rmdir(work) == 0);
    puts("chroot probe passed");
    return 0;
}
