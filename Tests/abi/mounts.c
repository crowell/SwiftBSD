// Run only in a disposable VM with the stock GENERIC modules available.
#include <sys/types.h>
#include <sys/inotify.h>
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
    fprintf(stderr, "mounts line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define ERROR(call, e) CHECK((call) == -1 && errno == (e))
#define ARG(s) { (void *)(s), strlen(s) + 1 }

static int
is_listed(struct statfs *fs)
{
    struct statfs rows[32];
    int count = getfsstat(rows, sizeof(rows), MNT_NOWAIT);
    for (int i = 0; i < count; ++i)
        if (memcmp(&rows[i].f_fsid, &fs->f_fsid, sizeof(fsid_t)) == 0 &&
            !strcmp(rows[i].f_mntonname, fs->f_mntonname))
            return 1;
    return 0;
}

int
main(void)
{
    struct statfs initial, current, view;
    struct stat st;
    char dir[] = "/tmp/mnt.XXXXXX", file[80], other[80], alias[80];
    CHECK(mkdtemp(dir) != NULL);
    snprintf(file, sizeof(file), "%s/file", dir);
    snprintf(other, sizeof(other), "%s/covered", dir);
    CHECK(statfs(dir, &initial) == 0);
    int count = getfsstat(NULL, 0, MNT_NOWAIT);
    CHECK(count > 0);
    int fd = open(other, O_EXCL | O_RDWR | O_CREAT, 0600);
    CHECK(fd >= 0 && write(fd, "abc", 3) == 3 && close(fd) == 0);
    struct iovec opts[] = {
        ARG("fstype"), ARG("tmpfs"), ARG("fspath"), ARG(dir),
        ARG("mode"), ARG("0751"), ARG("from"), ARG("tmpfs"),
    };
    ERROR(nmount(opts, 3, 0), EINVAL);
    ERROR(nmount(NULL, 4, 0), EFAULT);
    ERROR(mount("tmpfs", dir, 0, NULL), EOPNOTSUPP);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0)
        _exit(setuid(65534) == 0 && nmount(opts, 8, 0) == -1 && errno == EPERM ? 0 : 1);
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(nmount(opts, 8, MNT_NOSUID | MNT_NOEXEC) == 0);
    CHECK(statfs(dir, &current) == 0);
    CHECK(!strcmp(current.f_fstypename, "tmpfs"));
    CHECK(!strcmp(current.f_mntonname, dir));
    CHECK((current.f_flags & (MNT_NOSUID | MNT_NOEXEC)) == (MNT_NOSUID | MNT_NOEXEC));
    CHECK(memcmp(&current.f_fsid, &initial.f_fsid, sizeof(fsid_t)) != 0);
    CHECK(stat(dir, &st) == 0 && (st.st_mode & 0777) == 0751);
    CHECK(getfsstat(NULL, 0, MNT_NOWAIT) == count + 1 && is_listed(&current));
    ERROR(stat(other, &st), ENOENT);
    fd = open(file, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && write(fd, "test", 4) == 4);
    CHECK(fstatfs(fd, &view) == 0 && !memcmp(&view.f_fsid, &current.f_fsid, sizeof(fsid_t)));
    ERROR(rename(file, "/tmp/mnt-out"), EXDEV);
    ERROR(link(file, "/tmp/mnt-out"), EXDEV);
    ERROR(unmount(dir, 0), EBUSY);
    int pathfd = open(file, O_PATH);
    CHECK(pathfd >= 0);
    CHECK(unlink(file) == 0);
    ERROR(unmount(dir, 0), EBUSY);
    CHECK(close(fd) == 0);
    ERROR(unmount(dir, 0), EBUSY);
    CHECK(fstatfs(pathfd, &view) == 0 && !memcmp(&view.f_fsid, &current.f_fsid, sizeof(fsid_t)));
    CHECK(close(pathfd) == 0);
    CHECK(mkdir(file, 0700) == 0 && chdir(file) == 0);
    ERROR(unmount(dir, 0), EBUSY);
    char cwd[128];
    CHECK(getcwd(cwd, sizeof(cwd)) && strcmp(cwd, file) == 0 && chdir("/tmp") == 0);
    CHECK(unmount(dir, 0) == 0);
    CHECK(getfsstat(NULL, 0, MNT_NOWAIT) == count && !is_listed(&current));
    ERROR(stat(file, &st), ENOENT);
    CHECK(stat(other, &st) == 0 && st.st_size == 3);
    CHECK(statfs(dir, &view) == 0 && !memcmp(&initial.f_fsid, &view.f_fsid, sizeof(fsid_t)));
    ERROR(unmount(dir, 0), EINVAL);
    // init(8) uses MNT_FORCE to clean up a possibly absent reroot mount.
    ERROR(unmount(file, MNT_FORCE), EINVAL);
    ERROR(unmount(file, 0), EINVAL);

    CHECK(nmount(opts, 8, MNT_RDONLY) == 0);
    CHECK(statfs(dir, &view) == 0 && (view.f_flags & MNT_RDONLY));
    ERROR(open(file, O_WRONLY | O_CREAT, 0600), EROFS);
    ERROR(chmod(dir, 0700), EROFS);
    char fsid[64];
    snprintf(fsid, sizeof(fsid), "FSID:%d:%d", view.f_fsid.val[0], view.f_fsid.val[1]);
    ERROR(unmount("malformed", MNT_BYFSID), EINVAL);
    int notify = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    CHECK(notify >= 0);
    int watch = inotify_add_watch(notify, dir, IN_ATTRIB);
    CHECK(watch >= 0);
    /* A live inotify watch pins the vnode during an ordinary unmount. */
    ERROR(unmount(fsid, MNT_BYFSID), EBUSY);
    CHECK(close(notify) == 0);
    CHECK(unmount(fsid, MNT_BYFSID) == 0);
    ERROR(unmount(fsid, MNT_BYFSID), ENOENT);

    /* Exercise the actual mount utilities, including their option names
     * and the FSID-based detach used by /sbin/umount. */
    char command[160];
    snprintf(command, sizeof(command), "/sbin/mount -t tmpfs -o mode=0711 tmpfs %s", dir);
    CHECK(system(command) == 0);
    CHECK(stat(dir, &st) == 0 && (st.st_mode & 0777) == 0711);
    snprintf(command, sizeof(command), "/sbin/umount %s", dir);
    CHECK(system(command) == 0 && stat(other, &st) == 0 && st.st_size == 3);

    fd = open(other, O_RDONLY);
    CHECK(fd >= 0 && mount("fdescfs", dir, 0, NULL) == 0);
    CHECK(statfs(dir, &view) == 0 && !strcmp(view.f_fstypename, "fdescfs") && is_listed(&view));
    snprintf(alias, sizeof(alias), "%s/%d", dir, fd);
    DIR *list = opendir(dir);
    CHECK(list != NULL);
    int found = 0;
    struct dirent *de;
    while ((de = readdir(list)) != NULL)
        found |= !strcmp(de->d_name, strrchr(alias, '/') + 1);
    CHECK(found && closedir(list) == 0);
    int copy = open(alias, O_RDONLY);
    char c;
    CHECK(copy >= 0 && read(fd, &c, 1) == 1 && c == 'a');
    CHECK(read(copy, &c, 1) == 1 && c == 'b');
    CHECK(close(fd) == 0 && close(copy) == 0 && unmount(dir, 0) == 0);
    CHECK(unlink(other) == 0 && rmdir(dir) == 0);
    /* A nested base directory must preserve its parent across a temporary
     * mount. The release's empty cron spool is never written directly. */
    const char *spool = "/var/cron/tabs";
    struct stat prior;
    CHECK(stat(spool, &prior) == 0 && S_ISDIR(prior.st_mode));
    CHECK(system("/sbin/mount -t tmpfs -o mode=0700 tmpfs /var/cron/tabs") == 0);
    CHECK(chdir(spool) == 0 && getcwd(cwd, sizeof(cwd)) && !strcmp(cwd, spool));
    CHECK(stat(".", &st) == 0 && (st.st_mode & 0777) == 0700 && st.st_dev != prior.st_dev);
    fd = open("probe", O_WRONLY | O_CREAT | O_EXCL, 0600);
    CHECK(fd >= 0 && close(fd) == 0);
    CHECK(chdir("..") == 0 && getcwd(cwd, sizeof(cwd)) && !strcmp(cwd, "/var/cron"));
    CHECK(stat("tabs/probe", &st) == 0);
    CHECK(unmount(spool, 0) == 0);
    ERROR(stat("tabs/probe", &st), ENOENT);
    CHECK(stat(spool, &st) == 0 && st.st_dev == prior.st_dev && st.st_ino == prior.st_ino);
    puts("mounts probe passed");
    return 0;
}
