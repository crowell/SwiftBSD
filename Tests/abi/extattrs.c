// Exercise all twelve native FreeBSD extended attribute calls on a scratch vnode.
#include <sys/types.h>
#include <sys/extattr.h>
#include <sys/stat.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "extattrs line %d failed (%s), errno %d\n",     \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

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
    puts("extattrs probe passed");
    return 0;
}
