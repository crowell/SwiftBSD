// Package profile only. Run unchanged on FreeBSD 15.2 and SwiftBSD.
#include <sys/types.h>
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

int
main(void)
{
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
