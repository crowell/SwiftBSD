// Exercise all twelve FreeBSD POSIX.1e ACL calls on a writable ACL mount.
#define _ACL_PRIVATE
#include <sys/types.h>
#include <sys/acl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "acl line %d failed (%s), errno %d\n",          \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static const char dir[] = "/tmp/acl-dir", file[] = "/tmp/acl-dir/file";
static const char linkpath[] = "/tmp/acl-link", sub[] = "/tmp/acl-dir/sub";
static struct acl perms = {
    .acl_maxcnt = ACL_MAX_ENTRIES, .acl_cnt = 6,
    .acl_entry = {
        { ACL_USER_OBJ, ACL_UNDEFINED_ID, 7 },
        { ACL_USER, 1234, 4 },
        { ACL_GROUP_OBJ, ACL_UNDEFINED_ID, 0 },
        { ACL_GROUP, 2345, 6 },
        { ACL_MASK, ACL_UNDEFINED_ID, 6 },
        { ACL_OTHER, ACL_UNDEFINED_ID, 0 }
    }
};

static int
validate(int fd)
{
    const int access = ACL_TYPE_ACCESS;
    struct acl test = perms;
    struct stat before, after;
    CHECK(fstat(fd, &before) == 0);
    CHECK(__acl_aclcheck_fd(fd, access, &test) == 0);
    test.acl_entry[1].ae_entry_type = ACL_ENTRY_TYPE_ALLOW;
    test.acl_entry[1].ae_flags = ACL_ENTRY_FILE_INHERIT;
    CHECK(__acl_aclcheck_fd(fd, access, &test) == 0);
    CHECK(__acl_aclcheck_fd(fd, ACL_TYPE_NFS4, &test) == -1 && errno == EINVAL);
    test.acl_entry[1].ae_id = ACL_UNDEFINED_ID;
    CHECK(__acl_aclcheck_fd(fd, access, &test) == -1 && errno == EINVAL);
    test = perms;
    test.acl_entry[1].ae_perm = 8;
    CHECK(__acl_aclcheck_fd(fd, access, &test) == -1 && errno == EINVAL);
    test = perms;
    test.acl_entry[4] = test.acl_entry[5];
    test.acl_cnt--;
    CHECK(__acl_aclcheck_fd(fd, access, &test) == -1 && errno == EINVAL);
    test = perms;
    test.acl_cnt = OLDACL_MAX_ENTRIES + 1;
    CHECK(__acl_aclcheck_fd(fd, access, &test) == -1 && errno == EINVAL);
    struct oldacl old = { .acl_cnt = 3, .acl_entry = {
        {ACL_USER_OBJ, ACL_UNDEFINED_ID, 7}, {ACL_GROUP_OBJ, ACL_UNDEFINED_ID, 5},
        {ACL_OTHER, ACL_UNDEFINED_ID, 1}
    }};
    CHECK(__acl_aclcheck_fd(fd, ACL_TYPE_ACCESS_OLD, (void *)&old) == 0);
    old.acl_cnt = -1;
    CHECK(__acl_aclcheck_fd(fd, ACL_TYPE_ACCESS_OLD, (void *)&old) == -1 && errno == EINVAL);
    CHECK(fstat(fd, &after) == 0 && before.st_mode == after.st_mode);
    return 0;
}

static int
permissions(uid_t user, gid_t group, int readable, int writable)
{
    int status, fd;
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(setgroups(0, NULL) == 0 && setgid(group) == 0 && setuid(user) == 0);
        fd = open(file, O_RDONLY);
        CHECK(readable ? fd >= 0 : fd == -1 && errno == EACCES);
        if (fd >= 0)
            close(fd);
        fd = open(file, O_WRONLY);
        CHECK(writable ? fd >= 0 : fd == -1 && errno == EACCES);
        if (fd >= 0)
            close(fd);
        CHECK(__acl_set_file(file, ACL_TYPE_ACCESS, &perms) == -1 && errno == EPERM);
        _exit(0);
    }
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    return 0;
}

int
main(void)
{
    const int a = ACL_TYPE_ACCESS, d = ACL_TYPE_DEFAULT;
    struct acl value = { .acl_maxcnt = ACL_MAX_ENTRIES };
    struct stat st;
    umask(0);
    CHECK(mkdir(dir, 0755) == 0);
    int parent = open(dir, O_RDONLY | O_DIRECTORY);
    CHECK(parent >= 0 && fpathconf(parent, _PC_ACL_EXTENDED) == 1);
    CHECK(__acl_get_fd(parent, d, &value) == 0 && value.acl_cnt == 0);
    CHECK(__acl_aclcheck_file(dir, d, &perms) == 0);
    CHECK(__acl_aclcheck_fd(parent, d, &perms) == 0);
    CHECK(__acl_set_fd(parent, d, &perms) == 0);
    CHECK(mkdir(sub, 0755) == 0);
    CHECK(__acl_get_file(sub, d, &value) == 0 && value.acl_cnt == 6);
    CHECK(__acl_delete_link(sub, d) == 0 && __acl_delete_file(sub, d) == 0);
    CHECK(__acl_get_link(sub, d, &value) == 0 && value.acl_cnt == 0);
    int fd = open(file, O_CREAT | O_EXCL | O_RDWR, 0644);
    CHECK(fd >= 0 && fstat(fd, &st) == 0 && (st.st_mode & 0777) == 0640);
    CHECK(validate(fd) == 0);
    CHECK(__acl_get_fd(fd, a, &value) == 0 && value.acl_cnt == 6);
    CHECK(value.acl_entry[1].ae_id == 1234 && value.acl_entry[4].ae_perm == 4);
    CHECK(__acl_delete_fd(parent, d) == 0);
    CHECK(__acl_delete_file(file, a) == -1 && errno == EINVAL);
    CHECK(__acl_delete_fd(fd, d) == -1 && errno == ENOTDIR);
    CHECK(__acl_aclcheck_fd(fd, d, &perms) == -1 && errno == EINVAL);
    value.acl_entry[4].ae_tag = ACL_OTHER;
    CHECK(__acl_aclcheck_fd(fd, a, &value) == -1 && errno == EINVAL);
    CHECK(__acl_set_fd(fd, a, &value) == -1 && errno == EINVAL);
    CHECK(permissions(3456, 2345, 1, 0) == 0);
    value = perms;
    value.acl_entry[1].ae_entry_type = ACL_ENTRY_TYPE_ALLOW;
    value.acl_entry[1].ae_flags = ACL_ENTRY_FILE_INHERIT;
    CHECK(__acl_set_fd(fd, a, &value) == 0);
    CHECK(__acl_get_fd(fd, a, &value) == 0);
    CHECK(value.acl_entry[1].ae_entry_type == 0 && value.acl_entry[1].ae_flags == 0);
    CHECK(__acl_set_file(file, a, &perms) == 0);
    CHECK(fstat(fd, &st) == 0 && (st.st_mode & 0777) == 0760);
    CHECK(permissions(1234, 2345, 1, 0) == 0); // named user precedes group
    CHECK(permissions(3456, 2345, 1, 1) == 0);
    CHECK(permissions(3456, 3456, 0, 0) == 0);
    CHECK(fchmod(fd, 0600) == 0);
    CHECK(permissions(1234, 2345, 0, 0) == 0);
    CHECK(symlink(file, linkpath) == 0);
    CHECK(__acl_aclcheck_link(linkpath, a, &perms) == 0);
    CHECK(__acl_set_link(linkpath, a, &perms) == 0);
    CHECK(__acl_get_link(linkpath, a, &value) == 0 && value.acl_entry[4].ae_perm == 6);
    CHECK(__acl_get_file(linkpath, a, &value) == 0 && value.acl_cnt == 6);
    CHECK(value.acl_entry[1].ae_perm == 4 && value.acl_entry[4].ae_perm == 0);
    CHECK(unlink(linkpath) == 0 && unlink(file) == 0);
    CHECK(__acl_get_fd(fd, a, &value) == 0 && value.acl_cnt == 6);
    CHECK(close(fd) == 0 && close(parent) == 0);
    CHECK(rmdir(sub) == 0 && rmdir(dir) == 0);
    puts("acl probe passed");
    return 0;
}
