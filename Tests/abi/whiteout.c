// Whiteout dirents on private tmpfs mounts. getdirentries(2) sees DT_WHT,
// even though libc readdir(3) and normal pathname lookup hide whiteouts.
#include <sys/param.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "whiteout line %d: %s, errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define ERROR(call, e) CHECK((call) == -1 && errno == (e))
#define ARG(s) { (void *)(s), strlen(s) + 1 }
#define WHITEOUT(fd, name) mknodat((fd), (name), S_IFWHT, 0)

static int
entry(const char *name, int type)
{
    _Alignas(struct dirent) char bytes[4096];
    int fd = open(".", O_RDONLY | O_DIRECTORY);
    CHECK(fd >= 0);
    int seen = 0;
    for (;;) {
        ssize_t n = getdirentries(fd, bytes, sizeof(bytes), NULL);
        CHECK(n >= 0);
        if (!n) break;
        for (ssize_t i = 0; i < n; ) {
            struct dirent *d = (struct dirent *)(bytes + i);
            CHECK(d->d_reclen && d->d_reclen <= n - i);
            if (!strcmp(d->d_name, name)) {
                CHECK(d->d_type == type && (type != DT_WHT || d->d_fileno == 1));
                seen++;
            }
            i += d->d_reclen;
        }
    }
    CHECK(close(fd) == 0 && seen == (type >= 0));
    return 0;
}

static int
unprivileged(void)
{
    CHECK(setuid(65534) == 0);
    ERROR(WHITEOUT(AT_FDCWD, "writable/new"), EPERM);
    ERROR(undelete("covered"), EACCES);
    CHECK(undelete("writable/hidden") == 0);
    return 0;
}

int
main(void)
{
    struct stat st;
    char dir[] = "/tmp/whiteout.XXXXXX";
    CHECK(mkdtemp(dir));
    struct iovec opts[] = {
        ARG("fstype"), ARG("tmpfs"), ARG("fspath"), ARG(dir),
        ARG("mode"), ARG("0755"), ARG("from"), ARG("tmpfs"),
    };
    CHECK(nmount(opts, nitems(opts), MNT_NOSUID | MNT_NOEXEC) == 0);
    CHECK(chdir(dir) == 0);
    int fd = open(".", O_DIRECTORY | O_RDONLY);
    CHECK(fd >= 0);
    CHECK(WHITEOUT(fd, "covered") == 0);
    CHECK(entry("covered", DT_WHT) == 0);
    ERROR(lstat("covered", &st), ENOENT);
    ERROR(open("covered", O_RDONLY), ENOENT);
    ERROR(unlink("covered"), ENOENT);
    ERROR(rename("covered", "renamed"), ENOENT);
    CHECK(mkdir("writable", 0700) == 0 && chmod("writable", 01777) == 0);
    CHECK(WHITEOUT(fd, "writable/hidden") == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (!pid) _exit(unprivileged());
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(rmdir("writable") == 0);
    CHECK(undelete("covered") == 0 && entry("covered", -1) == 0);
    ERROR(undelete("covered"), ENOENT);
    CHECK(WHITEOUT(fd, "reused") == 0);
    int file = open("reused", O_RDWR | O_CREAT | O_EXCL, 0600);
    CHECK(file >= 0 && write(file, "x", 1) == 1 && close(file) == 0);
    CHECK(entry("reused", DT_REG) == 0);
    ERROR(undelete("reused"), EEXIST);
    ERROR(WHITEOUT(fd, "reused"), EEXIST);
    CHECK(WHITEOUT(fd, "renamed") == 0 && rename("reused", "renamed") == 0);
    CHECK(entry("renamed", DT_REG) == 0 && stat("renamed", &st) == 0 && st.st_size == 1);
    CHECK(WHITEOUT(fd, "linked") == 0 && link("renamed", "linked") == 0);
    CHECK(entry("linked", DT_REG) == 0 && stat("linked", &st) == 0 && st.st_nlink == 2);
    CHECK(WHITEOUT(fd, "newdir") == 0 && mkdir("newdir", 0700) == 0);
    CHECK(entry("newdir", DT_DIR) == 0 && rmdir("newdir") == 0);
    CHECK(WHITEOUT(fd, "sym") == 0 && symlink("renamed", "sym") == 0);
    CHECK(entry("sym", DT_LNK) == 0);
    CHECK(close(fd) == 0);
    CHECK(chdir("/tmp") == 0 && unmount(dir, 0) == 0 && rmdir(dir) == 0);
    puts("whiteout probe passed");
    return 0;
}
