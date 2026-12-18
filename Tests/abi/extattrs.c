// Exercise all twelve native FreeBSD extended attribute calls on a scratch vnode.
#include <sys/types.h>
#include <sys/extattr.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "extattrs line %d failed (%s), errno %d\n",     \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

#define ERROR(call, e) CHECK((call) == -1 && errno == (e))
#define ARG(s) { (void *)(s), strlen(s) + 1 }

static int
unprivileged(int fd)
{
    const int user = EXTATTR_NAMESPACE_USER, system = EXTATTR_NAMESPACE_SYSTEM;
    CHECK(setuid(65534) == 0);
    // The inherited descriptor is writable, but the current credentials
    // cannot read or write attributes on the root-owned 0600 file.
    ERROR(extattr_get_fd(fd, user, "one", NULL, 0), EACCES);
    ERROR(extattr_set_fd(fd, user, "one", "x", 1), EACCES);
    ERROR(extattr_list_fd(fd, system, NULL, 0), EPERM);
    ERROR(extattr_get_fd(fd, system, "one", NULL, 0), EPERM);
    ERROR(extattr_set_fd(fd, system, "one", "x", 1), EPERM);
    ERROR(extattr_delete_fd(fd, system, "one"), EPERM);
    CHECK(extattr_list_file(".", user, NULL, 0) == 5);
    ERROR(extattr_set_file(".", user, "root", "x", 1), EACCES);
    return 0;
}

static int
readonly(int fd, const char *dir)
{
    const int user = EXTATTR_NAMESPACE_USER, system = EXTATTR_NAMESPACE_SYSTEM;
    char buf[16];
    int status;

    // On tmpfs, SYSTEM attributes require privilege instead of VWRITE.
    // Test both pathname and read-only descriptor access on a fresh mount.
    ERROR(openat(fd, "denied", O_CREAT | O_EXCL | O_WRONLY, 0600), EROFS);
    ERROR(extattr_set_fd(fd, user, "root", "x", 1), EROFS);
    CHECK(extattr_list_fd(fd, system, NULL, 0) == 0);
    CHECK(extattr_set_file(dir, system, "root", "sys", 3) == 3);
    CHECK(extattr_list_file(dir, system, buf, sizeof(buf)) == 5 && !memcmp(buf, "\004root", 5));
    CHECK(extattr_list_link(dir, system, buf, 3) == 3 && !memcmp(buf, "\004ro", 3));
    CHECK(extattr_get_fd(fd, system, "root", buf, sizeof(buf)) == 3 && !memcmp(buf, "sys", 3));
    CHECK(extattr_set_fd(fd, system, "root", "new", 3) == 3);
    CHECK(extattr_get_file(dir, system, "root", buf, sizeof(buf)) == 3 && !memcmp(buf, "new", 3));
    CHECK(extattr_list_fd(fd, user, NULL, 0) == 0);
    ERROR(extattr_get_fd(fd, user, "root", NULL, 0), ENOATTR);
    ERROR(extattr_set_fd(fd, 3, "root", "x", 1), EPERM);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(setuid(65534) == 0);
        ERROR(extattr_set_fd(fd, user, "root", "x", 1), EROFS);
        ERROR(extattr_set_file(dir, system, "root", "x", 1), EPERM);
        ERROR(extattr_list_fd(fd, system, NULL, 0), EPERM);
        ERROR(extattr_get_fd(fd, system, "root", NULL, 0), EPERM);
        ERROR(extattr_delete_link(dir, system, "root"), EPERM);
        _exit(0);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(extattr_get_link(dir, system, "root", buf, sizeof(buf)) == 3 && !memcmp(buf, "new", 3));
    CHECK(extattr_delete_file(dir, system, "root") == 0);
    ERROR(extattr_delete_fd(fd, system, "root"), ENOATTR);
    CHECK(extattr_list_file(dir, system, NULL, 0) == 0);
    return 0;
}

static int
mounted(void)
{
    const int user = EXTATTR_NAMESPACE_USER, system = EXTATTR_NAMESPACE_SYSTEM;
    char dir[] = "/tmp/ea.XXXXXX", buf[16];
    CHECK(mkdtemp(dir) != NULL);
    CHECK(extattr_set_file(dir, user, "root", "old", 3) == 3);
    struct iovec opts[] = {
        ARG("fstype"), ARG("tmpfs"), ARG("fspath"), ARG(dir),
        ARG("mode"), ARG("0755"), ARG("from"), ARG("tmpfs"),
    };
    CHECK(nmount(opts, 8, MNT_NOSUID | MNT_NOEXEC) == 0 && chdir(dir) == 0);
    ERROR(extattr_get_file(".", user, "root", NULL, 0), ENOATTR);
    CHECK(extattr_set_file(".", user, "root", "new", 3) == 3);
    int fd = open("file", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && link("file", "hard") == 0 && symlink("file", "alias") == 0);
    CHECK(extattr_set_fd(fd, user, "one", "a", 1) == 1);
    CHECK(extattr_set_file("hard", user, "two", "b", 1) == 1);
    CHECK(extattr_set_fd(fd, system, "one", "s", 1) == 1);
    CHECK(extattr_list_file("alias", user, buf, sizeof(buf)) == 8 && !memcmp(buf, "\003two\003one", 8));
    CHECK(extattr_set_file("alias", user, "one", "ab", 2) == 2);
    CHECK(extattr_list_fd(fd, user, buf, sizeof(buf)) == 8 && !memcmp(buf, "\003one\003two", 8));
    CHECK(extattr_set_link("alias", user, "one", "l", 1) == 1);
    CHECK(extattr_get_link("alias", user, "one", buf, sizeof(buf)) == 1 && buf[0] == 'l');
    CHECK(extattr_get_file("hard", user, "one", buf, sizeof(buf)) == 2 && !memcmp(buf, "ab", 2));
    CHECK(extattr_get_fd(fd, system, "one", buf, sizeof(buf)) == 1 && buf[0] == 's');
    ERROR(extattr_get_fd(fd, 3, "one", NULL, 0), EPERM);
    CHECK(mkfifo("fifo", 0600) == 0);
    ERROR(extattr_set_file("fifo", user, "one", "v", 1), EOPNOTSUPP);
    ERROR(extattr_list_file("fifo", user, NULL, 0), EOPNOTSUPP);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0)
        _exit(unprivileged(fd));
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(extattr_delete_file("hard", user, "one") == 0);
    ERROR(extattr_get_fd(fd, user, "one", NULL, 0), ENOATTR);
    CHECK(close(fd) == 0 && chdir("/tmp") == 0 && unmount(dir, 0) == 0);
    CHECK(extattr_get_file(dir, user, "root", buf, sizeof(buf)) == 3 && !memcmp(buf, "old", 3));

    // A fresh mount must not inherit the previous mount's attributes.
    CHECK(nmount(opts, 8, MNT_RDONLY) == 0);
    CHECK(extattr_list_file(dir, user, NULL, 0) == 0);
    ERROR(extattr_get_file(dir, user, "root", NULL, 0), ENOATTR);
    ERROR(extattr_set_file(dir, user, "root", "x", 1), EROFS);
    ERROR(extattr_delete_file(dir, user, "root"), EROFS);
    fd = open(dir, O_RDONLY | O_DIRECTORY);
    CHECK(fd >= 0 && readonly(fd, dir) == 0 && close(fd) == 0);
    CHECK(unmount(dir, 0) == 0);
    CHECK(mount("fdescfs", dir, 0, NULL) == 0);
    ERROR(extattr_list_file(dir, user, NULL, 0), EOPNOTSUPP);
    ERROR(extattr_set_file(dir, user, "root", "x", 1), EOPNOTSUPP);
    CHECK(unmount(dir, 0) == 0 && rmdir(dir) == 0);
    return 0;
}

int
main(void)
{
    const int user = EXTATTR_NAMESPACE_USER, system = EXTATTR_NAMESPACE_SYSTEM;
    const char *path = "/tmp/ea-file", *alias = "/tmp/ea-link", *moved = "/tmp/ea-renamed";
    const unsigned char original[] = {0x41, 0, 0xff, 0x42};
    unsigned char buf[32];
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && symlink(path, alias) == 0);
    CHECK(extattr_get_fd(fd, user, "sample", NULL, 0) == -1 && errno == ENOATTR);
    CHECK(extattr_set_file(path, user, "sample", original, sizeof(original)) == 4);
    CHECK(extattr_get_file(alias, user, "sample", NULL, 0) == 4);
    CHECK(extattr_get_fd(fd, user, "sample", buf, 2) == 2 && memcmp(buf, original, 2) == 0);
    CHECK(extattr_list_fd(fd, user, NULL, 0) == 7);
    CHECK(extattr_list_file(path, user, buf, sizeof(buf)) == 7 && memcmp(buf, "\006sample", 7) == 0);

    // The symlink and its target may have distinct values with the same name.
    CHECK(extattr_set_link(alias, user, "sample", "abc", 3) == 3);
    CHECK(extattr_get_link(alias, user, "sample", buf, sizeof(buf)) == 3 && memcmp(buf, "abc", 3) == 0);
    CHECK(extattr_list_link(alias, user, buf, sizeof(buf)) == 7 && memcmp(buf, "\006sample", 7) == 0);
    CHECK(extattr_get_file(alias, user, "sample", buf, sizeof(buf)) == 4 && memcmp(buf, original, 4) == 0);
    CHECK(extattr_delete_link(alias, user, "sample") == 0);
    CHECK(extattr_delete_file(alias, user, "sample") == 0);
    CHECK(extattr_list_fd(fd, user, NULL, 0) == 0);

    CHECK(extattr_set_fd(fd, user, "sample", "", 0) == 0);
    CHECK(extattr_get_file(path, user, "sample", NULL, 0) == 0);
    CHECK(extattr_set_fd(fd, user, "sample", "changed", 7) == 7);
    if (geteuid() == 0) {
        CHECK(extattr_set_fd(fd, system, "sample", "sys", 3) == 3);
        CHECK(extattr_get_fd(fd, system, "sample", buf, sizeof(buf)) == 3 && memcmp(buf, "sys", 3) == 0);
        CHECK(extattr_delete_fd(fd, system, "sample") == 0);
    }
    CHECK(rename(path, moved) == 0 && unlink(alias) == 0);
    CHECK(extattr_get_file(moved, user, "sample", NULL, 0) == 7);
    CHECK(unlink(moved) == 0);
    CHECK(extattr_get_fd(fd, user, "sample", buf, sizeof(buf)) == 7 && memcmp(buf, "changed", 7) == 0);
    CHECK(extattr_delete_fd(fd, user, "sample") == 0);
    CHECK(extattr_delete_fd(fd, user, "sample") == -1 && errno == ENOATTR);
    CHECK(close(fd) == 0);

    CHECK(mkdir(path, 0700) == 0);
    CHECK(extattr_set_file(path, user, "tag", "dir", 3) == 3);
    CHECK(extattr_get_file(path, user, "tag", NULL, 0) == 3);
    CHECK(rmdir(path) == 0);
    if (geteuid() == 0)
        CHECK(mounted() == 0);
    puts("extattrs probe passed");
    return 0;
}
