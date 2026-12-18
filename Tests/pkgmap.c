// Package profile only. Run unchanged on FreeBSD 15.2 and SwiftBSD.
#include <sys/types.h>
#include <stdint.h>
#include <sys/endian.h>
#include <sys/mount.h>
#include <ufs/ufs/quota.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                               \
    if (!(test)) {                                                     \
        fprintf(stderr, "pkgmap line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                   \
        return 1;                                                      \
    }                                                                  \
} while (0)

#define ERROR(call, e) CHECK((call) == -1 && errno == (e))
#define Q(c, t, i, p) quotactl(".", QCMD(c, t), i, p)

static int
quota_user(void)
{
    struct dqblk row;
    int bits;

    CHECK(setgid(43) == 0 && setuid(42) == 0);
    ERROR(Q(Q_QUOTAON, USRQUOTA, 0, NULL), EPERM);
    ERROR(Q(Q_QUOTAOFF, USRQUOTA, 0, NULL), EPERM);
    ERROR(Q(Q_GETQUOTA, USRQUOTA, 0, &row), EPERM);
    ERROR(Q(Q_GETQUOTA, GRPQUOTA, 44, &row), EPERM);
    ERROR(Q(Q_SETQUOTA, USRQUOTA, 42, NULL), EFAULT);
    ERROR(Q(Q_SETQUOTA, USRQUOTA, 42, &row), EPERM);
    ERROR(Q(Q_SETUSE, USRQUOTA, 42, &row), EPERM);
    CHECK(Q(Q_GETQUOTASIZE, GRPQUOTA, 0, &bits) == 0 && bits == 64);
    CHECK(Q(Q_GETQUOTA, USRQUOTA, -1, &row) == 0 && row.dqb_ihardlimit == 2);
    CHECK(Q(Q_GETQUOTA, GRPQUOTA, -1, &row) == 0 && row.dqb_bhardlimit == 1);
    int fd = open("item", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0);
    ERROR(open("over", O_CREAT | O_EXCL | O_RDWR, 0600), EDQUOT);
    ERROR(write(fd, "x", 1), EDQUOT);
    CHECK(Q(Q_GETQUOTA, USRQUOTA, -1, &row) == 0);
    CHECK(row.dqb_curinodes == 1 && row.dqb_curblocks == 0);
    CHECK(Q(Q_GETQUOTA, GRPQUOTA, -1, &row) == 0);
    CHECK(row.dqb_curinodes == 1 && row.dqb_curblocks == 0);
    CHECK(unlink("item") == 0);
    CHECK(Q(Q_GETQUOTA, USRQUOTA, -1, &row) == 0 && row.dqb_curinodes == 1);
    CHECK(close(fd) == 0);
    CHECK(Q(Q_GETQUOTA, USRQUOTA, -1, &row) == 0 && row.dqb_curinodes == 0);
    CHECK(Q(Q_SYNC, USRQUOTA, 0, NULL) == 0);
    return 0;
}

// Only run on disposable package volumes. Refuse to replace any existing
// quota configuration, and use new files in a private test directory.
static int
quota(const char *path)
{
    struct dqblk row;
    struct dqblk32 small;
    struct statfs fs;
    int status, bits;

    CHECK(chdir(path) == 0 && statfs(".", &fs) == 0 && !(fs.f_flags & MNT_QUOTA));
    CHECK(mkdir("pkgquota", 0700) == 0 && chdir("pkgquota") == 0);
    CHECK(chown(".", 0, 43) == 0 && chmod(".", 0777) == 0);
    ERROR(Q(Q_GETQUOTASIZE, USRQUOTA, 0, NULL), EINVAL);
    ERROR(Q(Q_GETQUOTA, USRQUOTA, -1, NULL), EINVAL);
    ERROR(Q(Q_SETQUOTA, USRQUOTA, 0, NULL), EFAULT);
    ERROR(Q(Q_SETUSE, GRPQUOTA, 0, &row), EINVAL);
    ERROR(Q(Q_SYNC, 2, 0, NULL), EINVAL);
    ERROR(Q(Q_QUOTAON, USRQUOTA, 0, "absent"), ENOENT);
    ERROR(Q(Q_QUOTAON, USRQUOTA, 0, "."), EISDIR);
    CHECK(Q(Q_QUOTAOFF, USRQUOTA, 0, NULL) == 0);
    CHECK(Q(Q_SYNC, USRQUOTA, 0, NULL) == 0);
    int fd = open("user", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && close(fd) == 0);
    fd = open("group", O_CREAT | O_EXCL | O_RDWR, 0600);
    struct dqhdr64 hdr = {
        .dqh_magic = Q_DQHDR64_MAGIC,
        .dqh_version = htobe32(Q_DQHDR64_VERSION),
        .dqh_hdrlen = htobe32(sizeof(hdr)),
        .dqh_reclen = htobe32(sizeof(row)),
    };
    CHECK(fd >= 0 && write(fd, &hdr, sizeof(hdr)) == sizeof(hdr) && close(fd) == 0);
    CHECK(Q(Q_QUOTAON, USRQUOTA, 0, "user") == 0);
    CHECK(Q(Q_QUOTAON, GRPQUOTA, 0, "group") == 0);
    CHECK(statfs(".", &fs) == 0 && (fs.f_flags & MNT_QUOTA));
    CHECK(Q(Q_GETQUOTASIZE, USRQUOTA, -1, &bits) == 0 && bits == 32);
    CHECK(Q(Q_GETQUOTASIZE, GRPQUOTA, -1, &bits) == 0 && bits == 64);
    ERROR(Q(Q_GETQUOTA, USRQUOTA, -2, &row), EINVAL);
    ERROR(Q(Q_GETQUOTA, USRQUOTA, -1, NULL), EFAULT);
    small = (struct dqblk32){ .dqb_ihardlimit = 2, .dqb_curinodes = 9 };
    CHECK(Q(Q_SETQUOTA32, USRQUOTA, 42, &small) == 0);
    CHECK(Q(Q_GETQUOTA, USRQUOTA, 42, &row) == 0);
    CHECK(row.dqb_ihardlimit == 2 && row.dqb_curinodes == 0 && row.dqb_itime > 0);
    CHECK(Q(Q_SETUSE32, USRQUOTA, 42, &small) == 0);
    CHECK(Q(Q_GETQUOTA32, USRQUOTA, 42, &small) == 0 && small.dqb_curinodes == 9);
    row = (struct dqblk){0};
    CHECK(Q(Q_SETUSE, USRQUOTA, 42, &row) == 0);
    row.dqb_bhardlimit = 1;
    row.dqb_ihardlimit = 1ULL << 40;
    CHECK(Q(Q_SETQUOTA, GRPQUOTA, 43, &row) == 0);
    CHECK(Q(Q_GETQUOTA32, GRPQUOTA, 43, &small) == 0 && small.dqb_ihardlimit == UINT32_MAX);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0)
        _exit(quota_user());
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(Q(Q_SYNC, GRPQUOTA, 0, NULL) == 0);
    CHECK(Q(Q_QUOTAOFF, GRPQUOTA, 0, NULL) == 0);
    CHECK(Q(Q_QUOTAOFF, USRQUOTA, 0, NULL) == 0);
    CHECK(Q(Q_QUOTAON, GRPQUOTA, 0, "group") == 0);
    CHECK(Q(Q_GETQUOTA, GRPQUOTA, 43, &row) == 0 && row.dqb_ihardlimit == 1ULL << 40);
    CHECK(row.dqb_bhardlimit == 1 && row.dqb_curinodes == 0 && row.dqb_curblocks == 0);
    CHECK(Q(Q_QUOTAOFF, GRPQUOTA, 0, NULL) == 0);
    CHECK(unlink("user") == 0 && unlink("group") == 0);
    CHECK(chdir("..") == 0 && rmdir("pkgquota") == 0);
    puts("quota probe passed");
    return 0;
}

int
main(int argc, char **argv)
{
    if (argc == 3 && strcmp(argv[1], "--quota") == 0)
        return quota(argv[2]);
    const size_t page = 4096;
    const int rw = PROT_READ | PROT_WRITE;
    const char tail[] = "short tail";
    const size_t n = sizeof(tail) - 1;
    unsigned char byte;
    char name[48];
    struct stat st;
    int status;

    CHECK(getpagesize() == page);
    snprintf(name, sizeof(name), "swiftbsd-pkgmap-%d", getpid());
    // cp uses a search-only directory descriptor for its destination.
    int dir = open("/tmp", O_SEARCH | O_DIRECTORY);
    CHECK(dir >= 0 && fstat(dir, &st) == 0 && S_ISDIR(st.st_mode));
    CHECK(read(dir, &byte, 1) == -1 && errno == EBADF);
    int fd = openat(dir, name, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && ftruncate(fd, page) == 0);
    int ro = openat(dir, name, O_RDONLY);
    CHECK(ro >= 0);
    unsigned char *p = mmap(NULL, page, rw, MAP_SHARED, fd, 0);
    unsigned char *q = mmap(NULL, page, PROT_READ, MAP_SHARED, ro, 0);
    CHECK(p != MAP_FAILED && q != MAP_FAILED && p != q);
    CHECK(mmap(NULL, page, rw, MAP_SHARED, ro, 0) == MAP_FAILED && errno == EACCES);
    CHECK(mprotect(q, page, rw) == -1 && errno == EACCES);
    CHECK(mprotect(p, page, PROT_READ) == 0 && mprotect(p, page, rw) == 0);
    CHECK(p[0] == 0 && q[page - 1] == 0);
    p[0] = 'A';
    p[page - 1] = 'Z';
    CHECK(q[0] == 'A' && q[page - 1] == 'Z');
    CHECK(pread(ro, &byte, 1, page - 1) == 1 && byte == 'Z');
    CHECK(pwrite(fd, "B", 1, 1) == 1 && p[1] == 'B' && q[1] == 'B');
    CHECK(msync(p, page, MS_SYNC) == 0);

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(close(fd) == 0 && close(ro) == 0 && close(dir) == 0);
        CHECK(mprotect(q, page, PROT_NONE) == 0 && mprotect(q, page, PROT_READ) == 0);
        CHECK(mprotect(q, page, rw) == -1 && errno == EACCES);
        CHECK(q[0] == 'A' && q[1] == 'B');
        p[2] = 'C';
        CHECK(q[2] == 'C' && msync(p, page, MS_SYNC) == 0);
        _exit(0);
    }
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(p[2] == 'C' && q[2] == 'C');
    CHECK(pread(fd, &byte, 1, 2) == 1 && byte == 'C');
    CHECK(unlinkat(dir, name, 0) == 0 && close(fd) == 0 && close(ro) == 0);

    // Recreating the name must not recycle the storage pinned by p and q.
    int dest = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_TRUNC, 0600);
    CHECK(dest >= 0 && write(dest, "new", 3) == 3);
    CHECK(pwrite(dest, tail, n, page) == n && close(dest) == 0);
    ro = openat(dir, name, O_RDONLY);
    CHECK(ro >= 0 && fstat(ro, &st) == 0 && st.st_size == page + n);
    CHECK(unlinkat(dir, name, 0) == 0 && close(dir) == 0);
    CHECK(!memcmp(q, "ABC", 3) && p[page - 1] == 'Z');
    p[0] = 'D';
    CHECK(msync(p, page, MS_SYNC) == 0 && q[0] == 'D');
    CHECK(pread(ro, &byte, 1, 0) == 1 && byte == 'n');
    CHECK(munmap(p, page) == 0 && q[0] == 'D' && munmap(q, page) == 0);

    // The final partial page starts at a nonzero file offset. Its unused
    // bytes must read as zero even after the last descriptor is closed.
    unsigned char *last = mmap(NULL, n, PROT_READ, MAP_SHARED, ro, page);
    CHECK(last != MAP_FAILED && close(ro) == 0);
    CHECK(!memcmp(last, tail, n));
    for (size_t i = n; i < page; i++)
        CHECK(last[i] == 0);
    CHECK(mprotect(last, n, rw) == -1 && errno == EACCES);
    CHECK(munmap(last, n) == 0);
    puts("pkgmap probe passed");
    return 0;
}
