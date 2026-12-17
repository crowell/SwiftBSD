// FreeBSD userland runtimes publish private code using cache maintenance
// and mprotect. Exercise the same protection changes across a fork.
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { perror(#e); return 1; } } while (0)

int
main(void)
{
    size_t size = 16 * (size_t)getpagesize();
    const int rw = PROT_READ | PROT_WRITE, rx = PROT_READ | PROT_EXEC;
    char *p = mmap(NULL, size, rw, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(p != MAP_FAILED);
    p[0] = 17;
    p[size - 1] = 23;
    __builtin___clear_cache(p, p + size);
    CHECK(mprotect(p, size, rx) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(mprotect(p, size, rw) == 0);
        p[0] = 19;
        p[size / 2] = 42;
        __builtin___clear_cache(p, p + size);
        CHECK(mprotect(p, size, rx) == 0 && p[0] == 19 && p[size / 2] == 42);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(p[0] == 17 && p[size / 2] == 0 && p[size - 1] == 23);
    CHECK(mprotect(p, size, rw) == 0);
    p[size - 1] = 24;
    CHECK(munmap(p, size) == 0);
    puts("codecache probe passed");
    return 0;
}
