// Exercise the release runtime linker above a large zero-initialized segment.
#include <sys/mman.h>
#include <sys/wait.h>
#include <stdio.h>
#include <unistd.h>

static volatile unsigned char arena[64 * 1024 * 1024];
#define LAST (sizeof(arena) - 1)
#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "largeelf line %d failed (%s)\n", __LINE__, #e); \
    return 1; } } while (0)

int main(void) {
    unsigned char *p = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(p != MAP_FAILED);
    p[0] = 1;
    CHECK(!arena[0] && !arena[32 << 20] && !arena[LAST]);
    arena[LAST] = 71;
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        if (arena[LAST] != 71 || arena[32 << 20]) _exit(2);
        arena[LAST] = 42;
        arena[32 << 20] = 7;
        _exit(arena[LAST] == 42 && arena[32 << 20] == 7 ? 0 : 3);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(arena[LAST] == 71 && !arena[32 << 20] && p[0] == 1);
    CHECK(munmap(p, 8192) == 0);
    puts("largeelf probe passed");
    return 0;
}
