// Check real FreeBSD libc mapping calls on a private, anonymous arena.
#include <sys/mman.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(expr) do {                                                \
    errno = 0;                                                          \
    if (!(expr)) {                                                      \
        fprintf(stderr, "pages line %d failed (%s), errno %d\n",        \
            __LINE__, #expr, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    size_t n = (size_t)getpagesize();
    unsigned char *p = mmap(NULL, 3*n, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANON, -1, 0);
    char vec[3] = { 0, 0, 42 };
    CHECK(p != MAP_FAILED);
    p[0] = 7;
    p[n] = 8;
    p[2*n] = 9;
    CHECK(mincore(p+1, n, vec) == 0);
    CHECK((vec[0] & MINCORE_INCORE) && (vec[1] & MINCORE_INCORE) && vec[2] == 42);
    CHECK(mincore(p, n, NULL) == -1 && errno == EFAULT);
    CHECK(msync(p+1, n, MS_SYNC) == 0);
    CHECK(msync(p, n, MS_ASYNC | MS_INVALIDATE) == -1 && errno == EINVAL);
    CHECK(madvise(p, n, -1) == -1 && errno == EINVAL);
    CHECK(madvise(p, n, MADV_DONTNEED) == 0 && p[0] == 7);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(madvise(p+n, n, MADV_FREE) == 0);
        CHECK(p[0] == 7 && p[2*n] == 9);
        p[n] = 23;
        CHECK(p[n] == 23);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(p[n] == 8);
    CHECK(mprotect(p+n, n, PROT_NONE) == 0);
    CHECK(madvise(p+n, n, MADV_FREE) == 0);
    CHECK(mprotect(p+n, n, PROT_READ | PROT_WRITE) == 0);
    // SwiftBSD reclaims immediately. FreeBSD may postpone this until pressure.
    CHECK(p[n] == 0 || (getenv("STOCK_FREEBSD_TEST") && p[n] == 8));
    p[n] = 33;
    CHECK(p[n] == 33);
    CHECK(munmap(p+n, n) == 0);
    CHECK(mincore(p, 3*n, vec) == -1 && errno == ENOMEM);
    CHECK(msync(p, 3*n, MS_SYNC) == -1 && errno == ENOMEM);
    CHECK(munmap(p, n) == 0 && munmap(p+2*n, n) == 0);
    puts("pages probe passed");
    return 0;
}
