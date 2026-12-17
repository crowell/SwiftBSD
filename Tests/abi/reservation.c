// Sparse anonymous reservations must survive fork, permit partial commitment
// by either mprotect or MAP_FIXED, and preserve data across PROT_NONE.
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "reservation line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)

int
main(void)
{
    const size_t page = (size_t)getpagesize();
    const int rw = PROT_READ | PROT_WRITE;
    const int flags = MAP_ANON | MAP_PRIVATE;
    char *p = mmap(NULL, 16 * page, PROT_NONE, flags, -1, 0);
    CHECK(p != MAP_FAILED);
    char state[16];
    CHECK(mincore(p, 16 * page, state) == 0);
    for (int i = 0; i < 16; i++)
        CHECK((state[i] & MINCORE_INCORE) == 0);
    CHECK(mmap(p + page, 2 * page, rw, flags | MAP_FIXED, -1, 0) == p + page);
    CHECK(p[page] == 0 && p[3 * page - 1] == 0);
    p[page] = 42;
    CHECK(mprotect(p + 4 * page, 2 * page, rw) == 0);
    CHECK(p[4 * page] == 0 && p[6 * page - 1] == 0);
    p[4 * page] = 7;
    CHECK(mprotect(p, 5 * page, PROT_NONE) == 0);
    CHECK(mprotect(p, 5 * page, rw) == 0);
    CHECK(p[0] == 0 && p[page] == 42 && p[3 * page] == 0 && p[4 * page] == 7);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(mprotect(p + 8 * page, page, rw) == 0);
        p[8 * page] = 11;
        p[page] = 1;
        _exit(0);
    }
    int status = -1;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(mprotect(p + 8 * page, page, rw) == 0);
    CHECK(p[8 * page] == 0 && p[page] == 42);
    // A JIT decommits a run by replacing it with PROT_NONE. Unlike
    // mprotect, this discards data. Recommit through both interfaces.
    const int rx = PROT_READ | PROT_EXEC;
    CHECK(mmap(p + page, 3 * page, PROT_NONE, flags | MAP_FIXED, -1, 0) == p + page);
    CHECK(mprotect(p + page, page, rx) == 0 && p[page] == 0);
    CHECK(mmap(p + 2 * page, page, rx, flags | MAP_FIXED, -1, 0) == p + 2 * page);
    CHECK(p[2 * page] == 0 && p[4 * page] == 7);
    CHECK(mprotect(p + page, 3 * page, rw) == 0);
    p[2 * page] = 13;
    CHECK(mprotect(p + page, 3 * page, rx) == 0 && p[2 * page] == 13);
    CHECK(mmap(p + 2 * page, 2 * page, rw, flags | MAP_FIXED, -1, 0) == p + 2 * page);
    CHECK(p[2 * page] == 0 && p[4 * page] == 7);
    CHECK(munmap(p, 16 * page) == 0);
    puts("reservation probe passed");
    return 0;
}
