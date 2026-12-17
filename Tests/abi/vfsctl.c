// Compare against FreeBSD's tmpfs, not the UFS backing the GENERIC test root.
// None of the calls below may unlink ordinary names or mutate quota data.
#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/extattr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <ufs/ufs/quota.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "vfsctl line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define ERROR(call, e) CHECK((call) == -1 && errno == (e))
#define ARG(s) { (void *)(s), strlen(s) + 1 }

static int
unprivileged(void)
{
    CHECK(setuid(65534) == 0);
    ERROR(quotactl("file", QCMD(Q_QUOTAON, USRQUOTA), 1, NULL), EOPNOTSUPP);
    ERROR(extattrctl(".", 1, NULL, 0, NULL), EOPNOTSUPP);
    ERROR(undelete("file"), EACCES);
    ERROR(undelete("missing"), ENOENT);
    ERROR(undelete("sticky/owned"), EPERM);
    ERROR(quotactl("hidden/child", 0, 0, NULL), EACCES);
    ERROR(extattrctl("missing", 3, "hidden/child", 1, "name"), EACCES);
    ERROR(undelete("hidden/child"), EACCES);
    CHECK(cap_enter() == 0);
    ERROR(quotactl(".", 0, 0, NULL), ECAPMODE);
    ERROR(extattrctl(".", 0, NULL, 0, NULL), ECAPMODE);
    ERROR(undelete("missing"), ECAPMODE);
    return 0;
}

int
main(void)
{
    char dir[] = "/tmp/fsctl.XXXXXX";
    CHECK(mkdtemp(dir) != NULL);
    struct iovec opts[] = {
        ARG("fstype"), ARG("tmpfs"), ARG("fspath"), ARG(dir),
        ARG("mode"), ARG("0755"), ARG("from"), ARG("tmpfs"),
    };
    CHECK(nmount(opts, 8, MNT_NOSUID | MNT_NOEXEC) == 0);
    CHECK(chdir(dir) == 0);
    int fd = open("file", O_WRONLY | O_CREAT | O_EXCL, 0600);
    CHECK(fd >= 0 && write(fd, "x", 1) == 1 && close(fd) == 0);
    CHECK(symlink("missing", "dangling") == 0 && symlink("file", "link") == 0);
    CHECK(symlink("loop", "loop") == 0);
    CHECK(mkdir("sticky", 0700) == 0 && chmod("sticky", 01777) == 0);
    CHECK(mkdir("sticky/owned", 0700) == 0 && mkdir("hidden", 0700) == 0);
    struct dqblk dq;
    memset(&dq, 0x5a, sizeof(dq));
    struct dqblk saved = dq;
    ERROR(quotactl(NULL, 0, 0, NULL), EFAULT);
    ERROR(quotactl("missing", -1, -1, NULL), ENOENT);
    ERROR(quotactl("file/x", 0, 0, NULL), ENOTDIR);
    ERROR(quotactl("loop", 0, 0, NULL), ELOOP);
    ERROR(quotactl("dangling", 0, 0, NULL), ENOENT);
    ERROR(quotactl("link", QCMD(Q_GETQUOTA, USRQUOTA), 0, &dq), EOPNOTSUPP);
    CHECK(memcmp(&dq, &saved, sizeof(dq)) == 0);
    ERROR(quotactl("file", QCMD(Q_SETQUOTA, GRPQUOTA), -1, NULL), EOPNOTSUPP);
    ERROR(quotactl(".", -1, -1, (void *)1), EOPNOTSUPP);
    char name[NAME_MAX + 2];
    memset(name, 'x', sizeof(name));
    name[NAME_MAX + 1] = 0;
    ERROR(extattrctl("missing", 3, "file", 1, name), ENAMETOOLONG);
    name[NAME_MAX] = 0;
    ERROR(extattrctl("file", 3, "link", 1, name), EOPNOTSUPP);
    ERROR(extattrctl("missing", 3, NULL, 1, (void *)1), EFAULT);
    ERROR(extattrctl(NULL, 3, "missing", 1, "name"), ENOENT);
    ERROR(extattrctl("file", 3, "loop", 1, "name"), ELOOP);
    ERROR(extattrctl("missing", 3, "file/x", 1, "name"), ENOTDIR);
    ERROR(extattrctl("file", 3, "dangling", 1, "name"), ENOENT);
    ERROR(extattrctl("dangling", 1, NULL, 0, NULL), ENOENT);
    ERROR(extattrctl(NULL, 1, NULL, 0, NULL), EFAULT);
    ERROR(extattrctl(".", -1, NULL, -1, NULL), EOPNOTSUPP);
    ERROR(undelete(NULL), EFAULT);
    ERROR(undelete(""), ENOENT);
    ERROR(undelete("missing"), ENOENT);
    ERROR(undelete("file/x"), ENOTDIR);
    ERROR(undelete("file/"), ENOTDIR);
    ERROR(undelete("/"), EISDIR);
    ERROR(undelete("loop"), EEXIST);
    ERROR(undelete("file"), EEXIST);
    ERROR(undelete("hidden"), EEXIST);
    ERROR(undelete("dangling"), EEXIST);
    ERROR(undelete("."), EINVAL);
    ERROR(undelete(".."), EINVAL);
    struct stat st;
    CHECK(stat("file", &st) == 0 && st.st_size == 1);
    CHECK(lstat("dangling", &st) == 0 && S_ISLNK(st.st_mode));
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0)
        _exit(unprivileged());
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(unlink("file") == 0);
    ERROR(undelete("file"), ENOENT);
    CHECK(chdir("/tmp") == 0 && unmount(dir, 0) == 0 && rmdir(dir) == 0);
    puts("vfsctl probe passed");
    return 0;
}
