// Verify the LP64 kinfo_file layout using the release's own headers.
#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <errno.h>
#include <stddef.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "procfiles line %d (%s), errno %d\n", __LINE__, #expr, errno); \
    return 1; } } while (0)

_Static_assert(offsetof(struct kinfo_file, kf_path) == 368, "packed header");
_Static_assert(offsetof(struct kinfo_file, kf_un.kf_sock.kf_sock_recvq) == 332, "recvq");
_Static_assert(offsetof(struct kinfo_file, kf_un.kf_pipe.kf_pipe_buffer_cnt) == 320, "pipe");
_Static_assert(offsetof(struct kinfo_file, kf_un.kf_proc.kf_pid) == 304, "procdesc");

static int
report(int fd, const char *name)
{
    cap_rights_t rights;
    struct stat st;
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_FILEDESC, getpid()};
    size_t sz;
    CHECK(fstat(fd, &st) == 0);
    CHECK(cap_rights_get(fd, &rights) == 0);
    CHECK(sysctl(mib, 4, NULL, &sz, NULL, 0) == 0 && sz > 0);
    char *bytes = malloc(sz);
    CHECK(bytes != NULL);
    CHECK(sysctl(mib, 4, bytes, &sz, NULL, 0) == 0);
    int found = 0;
    for (size_t off = 0; off < sz;) {
        const struct kinfo_file *k = (const void *)(bytes + off);
        CHECK(sz - off >= offsetof(struct kinfo_file, kf_path) + 1);
        CHECK(k->kf_structsize > 0 && (k->kf_structsize % 8) == 0);
        CHECK((size_t)k->kf_structsize <= sz - off);
        CHECK((size_t)k->kf_structsize >= offsetof(struct kinfo_file, kf_path) + 1);
        CHECK((size_t)k->kf_structsize <= sizeof(*k));
        CHECK(memchr(k->kf_path, 0, k->kf_structsize - offsetof(struct kinfo_file, kf_path)) != NULL);
        off += k->kf_structsize;
        if (k->kf_fd == fd) {
            CHECK(k->kf_type == KF_TYPE_VNODE && (k->kf_status & KF_ATTR_VALID) != 0);
            CHECK(k->kf_un.kf_file.kf_file_mode == st.st_mode);
            CHECK(k->kf_un.kf_file.kf_file_fileid == st.st_ino);
            CHECK(k->kf_un.kf_file.kf_file_nlink == st.st_nlink);
            if (S_ISFIFO(st.st_mode)) {
                CHECK(k->kf_un.kf_file.kf_file_type == KF_VTYPE_VFIFO);
                CHECK((k->kf_flags & (KF_FLAG_READ | KF_FLAG_WRITE)) == 0);
            } else {
                CHECK(k->kf_un.kf_file.kf_file_size == 3 && k->kf_offset == 2);
                CHECK((k->kf_flags & (KF_FLAG_READ | KF_FLAG_WRITE)) == (KF_FLAG_READ | KF_FLAG_WRITE));
            }
            CHECK(memcmp(&k->kf_cap_rights, &rights, sizeof(rights)) == 0);
            if (name != NULL) {
                char resolved[PATH_MAX];
                CHECK(realpath(name, resolved));
                CHECK(!strcmp(k->kf_path, resolved));
            }
            ++found;
        }
    }
    free(bytes);
    CHECK(found == 1);
    return 0;
}

int
main(void)
{
    char file[] = "/tmp/procfiles.XXXXXX";
    int fd = mkstemp(file);
    CHECK(fd >= 0);
    CHECK(write(fd, "abc", 3) == 3 && lseek(fd, 2, SEEK_SET) == 2);
    // Warm the UFS name cache so vn_fullpath can recover the file name.
    struct stat st;
    CHECK(stat(file, &st) == 0);
    CHECK(report(fd, file) == 0);
    cap_rights_t rights;
    cap_rights_init(&rights, CAP_FSTAT);
    CHECK(cap_rights_limit(fd, &rights) == 0);
    CHECK(unlink(file) == 0 && report(fd, NULL) == 0);
    CHECK(close(fd) == 0);

    CHECK(mkfifo(file, 0600) == 0);
    fd = open(file, O_PATH);
    CHECK(fd >= 0 && report(fd, file) == 0);
    CHECK(close(fd) == 0 && unlink(file) == 0);

    struct kinfo_file cwd;
    size_t sz = sizeof(cwd);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_CWD, getpid()};
    CHECK(chdir("/tmp") == 0);
    CHECK(sysctl(mib, 4, &cwd, &sz, NULL, 0) == 0 && sz == sizeof(cwd));
    char resolved[PATH_MAX];
    CHECK(getcwd(resolved, sizeof(resolved)) != NULL);
    CHECK(cwd.kf_fd == KF_FD_TYPE_CWD && !strcmp(cwd.kf_path, resolved));
    CHECK(cwd.kf_ref_count == -1 && cwd.kf_offset == -1);
    int status;
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(setuid(65534) == 0);
        CHECK(sysctl(mib, 4, &cwd, &sz, NULL, 0) == -1 && errno == EPERM);
        _exit(0);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    puts("procfiles probe passed");
    return 0;
}
