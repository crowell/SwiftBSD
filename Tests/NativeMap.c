// Run inside a private test directory on the installed root.
#include <sys/mman.h>
#include <sys/wait.h>

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                     \
    if (!(test)) {                                                           \
        fprintf(stderr, "NativeMap:%d %s, errno %d\n", __LINE__, #test, errno); \
        return 1;                                                            \
    }                                                                        \
} while (0)

// Package catalog parsing can grow a single allocation past 128 MiB
// while the previous buffer remains live. Exercise every leaf table and
// leave 320 MiB live across fork so the COW credits need both frame banks.
static int
large_anonymous(void)
{
    const size_t stride = 2 << 20;
    const size_t size = 352 << 20;
    const size_t kept = 320 << 20;
    unsigned char *p = mmap(NULL, size, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(p != MAP_FAILED);
    for (size_t i = 0; i < size; i += stride) {
        CHECK(p[i] == 0 && p[i + stride - 1] == 0);
        p[i] = i / stride + 1;
        p[i + stride - 1] = 0xa5;
    }
    for (size_t i = 0; i < size; i += stride)
        CHECK(p[i] == i / stride + 1 && p[i + stride - 1] == 0xa5);
    CHECK(munmap(p + kept, size - kept) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        volatile unsigned char *copy = p;
        CHECK(copy[0] == 1 && copy[kept - 1] == 0xa5);
        copy[0] = copy[kept - 1] = 0;
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(p[0] == 1 && p[kept - 1] == 0xa5);
    CHECK(munmap(p, kept) == 0);
    return 0;
}

static int
archive(void)
{
    char path[] = "/tmp/archive-XXXXXX";
    const size_t end = 3 * 65536;
    int files[24];
    int fd = mkstemp(path);
    CHECK(fd >= 0);
    CHECK(write(fd, "head", 4) == 4 && pwrite(fd, "tail", 4, end) == 4);
    int ro = open(path, O_RDONLY);
    CHECK(ro >= 0 && close(fd) == 0);
    CHECK(unlink(path) == 0);
    for (size_t i = 0; i < 24; i++) {
        files[i] = dup(ro);
        CHECK(files[i] >= 0);
    }
    for (size_t i = 0; i < 24; i++)
        CHECK(close(files[i]) == 0);
    int rw = PROT_READ | PROT_WRITE;
    CHECK(mmap(NULL, end, rw, MAP_SHARED, ro, 0) == MAP_FAILED && errno == EACCES);
    unsigned char *p = mmap(NULL, end + 4, PROT_READ, MAP_SHARED, ro, 0);
    CHECK(p != MAP_FAILED && close(ro) == 0);
    CHECK(!memcmp(p, "head", 4) && !memcmp(p + end, "tail", 4));
    CHECK(p[65536] == 0 && p[end - 1] == 0 && p[end + 4] == 0);
    CHECK(mprotect(p + end, 4096, rw) == -1 && errno == EACCES);
    CHECK(munmap(p, end + 4) == 0);
    return 0;
}

int
main(void)
{
    // SQLite grows the WAL index in 32 KiB regions while older mappings
    // remain live. Use separate open descriptions for the two readers.
    const size_t region = 32768;
    int rw = PROT_READ | PROT_WRITE;
    int fd = open("wal-index", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && ftruncate(fd, region) == 0);
    CHECK(pwrite(fd, "A", 1, 0) == 1);
    int ro = open("wal-index", O_RDONLY);
    CHECK(ro >= 0);
    unsigned char *p = mmap(NULL, region, rw, MAP_SHARED, fd, 0);
    unsigned char *q = mmap(NULL, region, PROT_READ, MAP_SHARED, ro, 0);
    CHECK(p != MAP_FAILED && q != MAP_FAILED && p[0] == 'A' && q[0] == 'A');
    CHECK(mmap(NULL, region, rw, MAP_SHARED, ro, 0) == MAP_FAILED && errno == EACCES);
    CHECK(mprotect(q, region, rw) == -1 && errno == EACCES);
    p[1] = 'B';
    char byte;
    CHECK(q[1] == 'B' && pread(ro, &byte, 1, 1) == 1 && byte == 'B');
    CHECK(pwrite(fd, "C", 1, 2) == 1 && p[2] == 'C' && q[2] == 'C');
    CHECK(msync(p, region, MS_SYNC) == 0);
    CHECK(ftruncate(fd, 2 * region) == 0);
    unsigned char *second = mmap(NULL, region, rw, MAP_SHARED, fd, region);
    CHECK(second != MAP_FAILED && second[0] == 0);
    CHECK(pwrite(fd, "Z", 1, 3 * region - 1) == 1);
    unsigned char *third = mmap(NULL, region, rw, MAP_SHARED, fd, 2 * region);
    CHECK(third != MAP_FAILED && third[region - 1] == 'Z');
    CHECK(!memcmp(q, "ABC", 3) && second[0] == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(mprotect(q, region, rw) == -1 && errno == EACCES);
        second[0] = 'E';
        p[3] = 'D';
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(q[3] == 'D' && second[0] == 'E');
    CHECK(fsync(fd) == 0 && close(fd) == 0 && close(ro) == 0);
    // This last write has no file descriptor or explicit sync to save it.
    third[0] = 'F';
    CHECK(munmap(p, region) == 0 && !memcmp(q, "ABCD", 4));
    CHECK(munmap(q, region) == 0 && munmap(second, region) == 0);
    CHECK(munmap(third, region) == 0);
    ro = open("wal-index", O_RDONLY);
    CHECK(ro >= 0 && pread(ro, &byte, 1, 2 * region) == 1 && byte == 'F');
    CHECK(close(ro) == 0);

    // The final munmap must retire its vnode pin so SQLite can unlink.
    fd = open("retired", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && ftruncate(fd, region) == 0);
    p = mmap(NULL, region, rw, MAP_SHARED, fd, 0);
    CHECK(p != MAP_FAILED && close(fd) == 0);
    p[0] = 1;
    CHECK(munmap(p, region) == 0 && unlink("retired") == 0);
    puts("Native WAL mappings passed");
    CHECK(archive() == 0);
    puts("Native archive mappings passed");
    CHECK(large_anonymous() == 0);
    puts("Native large anonymous mappings passed");
    return 0;
}
