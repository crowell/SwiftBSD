// FreeBSD named and anonymous memory objects, independent of the filesystem.
#include <sys/capsicum.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do {                                                   \
    errno = 0;                                                          \
    if (!(e)) {                                                         \
        fprintf(stderr, "posixshm line %d failed (%s), errno %d\n",       \
            __LINE__, #e, errno);                                       \
        exit(1);                                                        \
    }                                                                   \
} while (0)

static char a[64], b[64];
static pid_t owner;

static void
cleanup(void)
{
    if (getpid() == owner) {
        shm_unlink(a);
        shm_unlink(b);
    }
}

static void
reap(pid_t child)
{
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

int
main(void)
{
    struct stat st;
    size_t page = getpagesize();
    owner = getpid();
    snprintf(a, sizeof(a), "/swiftbsd-shm-%d-%08x/a", owner, arc4random());
    snprintf(b, sizeof(b), "/swiftbsd-shm-%d-%08x/b", owner, arc4random());
    CHECK(shm_open(a, O_RDONLY, 0) == -1 && errno == ENOENT);
    CHECK(shm_open(b, O_RDONLY, 0) == -1 && errno == ENOENT);
    CHECK(atexit(cleanup) == 0);
    CHECK(shm_open("relative", O_CREAT | O_RDWR, 0600) == -1 && errno == EINVAL);
    CHECK(shm_open(SHM_ANON, O_RDONLY, 0) == -1 && errno == EINVAL);
    CHECK(shm_open(a, O_WRONLY, 0) == -1 && errno == EINVAL);
    CHECK(shm_rename(a, a, 0) == 0);
    CHECK(shm_rename(a, b, 3) == -1 && errno == EINVAL);
    CHECK(shm_rename(a, SHM_ANON, 0) == -1 && errno == EINVAL);
    mode_t old = umask(0027);
    int fd = shm_open(a, O_CREAT | O_EXCL | O_RDWR, 0666);
    umask(old);
    CHECK(fd >= 0 && (fcntl(fd, F_GETFD) & FD_CLOEXEC));
    CHECK(fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && (st.st_mode & 0777) == 0640);
    CHECK(st.st_size == 0 && st.st_uid == geteuid() && st.st_gid == getegid());
    ino_t ino = st.st_ino;
    CHECK(shm_open(a, O_CREAT | O_EXCL | O_RDWR, 0600) == -1 && errno == EEXIST);
    // Allocate beyond EOF, then reserve a smaller prefix without
    // changing the length or clobbering already initialized bytes.
    CHECK(posix_fallocate(fd, page, page) == 0);
    CHECK(fstat(fd, &st) == 0 && st.st_size == (off_t)(2 * page));
    unsigned char marker = 0xff;
    CHECK(pread(fd, &marker, 1, page - 1) == 1 && marker == 0);
    CHECK(pwrite(fd, "x", 1, 0) == 1);
    CHECK(posix_fallocate(fd, 0, page) == 0);
    CHECK(fstat(fd, &st) == 0 && st.st_size == (off_t)(2 * page));
    CHECK(pread(fd, &marker, 1, 0) == 1 && marker == 'x');
    CHECK(ftruncate(fd, 3 * page) == 0);
    CHECK(fstat(fd, &st) == 0 && st.st_size == 3 * page);
    CHECK(fchmod(fd, 0600) == 0);
    int ro = shm_open(a, O_RDONLY, 0);
    CHECK(ro >= 0 && fstat(ro, &st) == 0 && st.st_ino == ino && (st.st_mode & 0777) == 0600);
    CHECK(ftruncate(ro, page) == -1);
    int rw = PROT_READ | PROT_WRITE;
    CHECK(mmap(NULL, page, rw, MAP_SHARED, ro, 0) == MAP_FAILED && errno == EACCES);
    unsigned char *p = mmap(NULL, 3 * page, rw, MAP_SHARED, fd, 0);
    unsigned char *q = mmap(NULL, page, PROT_READ, MAP_SHARED, ro, page);
    CHECK(p != MAP_FAILED && q != MAP_FAILED && p != q && q[0] == 0);
    CHECK(mprotect(q, page, rw) == -1);
    p[page] = 39;
    CHECK(q[0] == 39);
    unsigned char value;
    CHECK(pread(ro, &value, 1, page) == 1 && value == 39);
    CHECK(pwrite(fd, "ab", 2, page - 1) == 2 && q[0] == 'b' && p[page - 1] == 'a');
    unsigned char *copy = mmap(NULL, page, rw, MAP_PRIVATE, ro, page);
    CHECK(copy != MAP_FAILED && copy[0] == 'b');
    copy[0] = 42;
    CHECK(q[0] == 'b' && munmap(copy, page) == 0);

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(setuid(65534) == 0);
        CHECK(shm_open(a, O_RDONLY, 0) == -1 && errno == EACCES);
        CHECK(shm_unlink(a) == -1 && errno == EACCES);
        CHECK(shm_rename(a, b, 0) == -1 && errno == EACCES);
        CHECK(close(fd) == 0 && close(ro) == 0);
        p[page] = 117;
        CHECK(q[0] == 117);
        _exit(0);
    }
    reap(child);
    CHECK(q[0] == 117 && munmap(q, page) == 0 && close(ro) == 0);
    int other = shm_open(b, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(other >= 0 && ftruncate(other, 7) == 0);
    CHECK(shm_rename(a, b, SHM_RENAME_NOREPLACE) == -1 && errno == EEXIST);
    CHECK(shm_rename(a, b, SHM_RENAME_EXCHANGE) == 0);
    ro = shm_open(b, O_RDONLY, 0);
    CHECK(ro >= 0 && fstat(ro, &st) == 0 && st.st_ino == ino);
    CHECK(shm_rename(b, a, 0) == 0);
    CHECK(shm_open(b, O_RDONLY, 0) == -1 && errno == ENOENT);
    CHECK(shm_unlink(a) == 0 && shm_unlink(a) == -1 && errno == ENOENT);
    CHECK(fstat(other, &st) == 0 && st.st_size == 7 && close(other) == 0);
    CHECK(close(fd) == 0 && close(ro) == 0);
    CHECK(munmap(p + page, page) == 0);
    p[0] = 23;
    p[2 * page] = 42;
    child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(p[0] == 23);
        p[2 * page] = 123;
        execl("/bin/sh", "sh", "-c", "exit 0", (char *)NULL);
        _exit(1);
    }
    reap(child);
    CHECK(p[2 * page] == 123);
    CHECK(munmap(p, page) == 0 && munmap(p + 2 * page, page) == 0);

    // Exercise reuse and destruction through both file and mapping lifetimes.
    for (int i = 0; i < 32; ++i) {
        fd = shm_open(SHM_ANON, O_RDWR, 0600);
        CHECK(fd >= 0 && ftruncate(fd, page) == 0);
        p = mmap(NULL, page, rw, MAP_SHARED, fd, 0);
        CHECK(p != MAP_FAILED && p[0] == 0 && close(fd) == 0);
        p[0] = 49;
        CHECK(munmap(p, page) == 0);
    }
    fd = syscall(SYS_shm_open2, SHM_ANON, O_RDWR, 0600,
        SHM_ALLOW_SEALING | SHM_GROW_ON_WRITE, NULL);
    CHECK(fd >= 0 && fcntl(fd, F_GETFD) == 0 && fcntl(fd, F_GET_SEALS) == 0);
    CHECK(write(fd, "hello", 5) == 5);
    CHECK(fstat(fd, &st) == 0 && st.st_size == 5);
    CHECK(ftruncate(fd, 2) == 0 && ftruncate(fd, page) == 0);
    p = mmap(NULL, page, rw, MAP_SHARED, fd, 0);
    CHECK(p != MAP_FAILED && p[1] == 'e' && p[2] == 0);

    // Freeze a read-only handle independently of the creator descriptor.
    cap_rights_t rights;
    int reader = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    CHECK(reader >= 0);
    CHECK(cap_rights_limit(reader, cap_rights_init(&rights, CAP_MMAP_R, CAP_FSTAT)) == 0);
    CHECK(mmap(NULL, page, rw, MAP_SHARED, reader, 0) == MAP_FAILED && errno == ENOTCAPABLE);
    q = mmap(NULL, page, PROT_READ, MAP_SHARED, reader, 0);
    CHECK(q != MAP_FAILED && close(reader) == 0 && q[1] == 'e');
    p[1] = 'w';
    CHECK(q[1] == 'w');
    CHECK(mprotect(q, page, rw) == -1 && errno == EACCES);
    CHECK(munmap(q, page) == 0);
    CHECK(fcntl(fd, F_ADD_SEALS, F_SEAL_WRITE) == -1 && errno == EBUSY);
    CHECK(munmap(p, page) == 0);
    CHECK(fcntl(fd, F_ADD_SEALS, F_SEAL_WRITE | F_SEAL_SHRINK | F_SEAL_GROW) == 0);
    CHECK(pwrite(fd, "x", 1, 0) == -1 && errno == EPERM);
    CHECK(ftruncate(fd, 0) == -1 && errno == EPERM);
    CHECK(ftruncate(fd, 2 * page) == -1 && errno == EPERM);
    CHECK(mmap(NULL, page, rw, MAP_SHARED, fd, 0) == MAP_FAILED && errno == EACCES);
    CHECK(close(fd) == 0);
    // No descriptor owns this mapping. Pages survive a child's partial
    // unmap and are reclaimed when the final alias disappears.
    p = mmap(NULL, 2 * page, rw, MAP_ANON | MAP_SHARED, -1, 0);
    CHECK(p != MAP_FAILED && p[0] == 0 && p[page] == 0);
    p[0] = 37;
    child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(p[0] == 37 && munmap(p, page) == 0);
        p[page] = 53;
        _exit(0);
    }
    reap(child);
    CHECK(p[0] == 37 && p[page] == 53 && munmap(p, 2 * page) == 0);
    for (int i = 0; i < 160; ++i) {
        p = mmap(NULL, page, rw, MAP_ANON | MAP_SHARED, -1, 0);
        CHECK(p != MAP_FAILED && p[0] == 0);
        p[0] = 81;
        CHECK(munmap(p, page) == 0);
    }
    puts("posixshm probe passed");
    return 0;
}
