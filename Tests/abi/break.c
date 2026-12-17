// FreeBSD's break(2) returns a pointer, unlike the libc brk(3) wrapper.
#include <sys/types.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "break line %d: %s, errno %d\n", __LINE__, #expr, errno); \
    return 1; \
} } while (0)

static uintptr_t
resize(uintptr_t end)
{
    return (uintptr_t)__syscall(SYS_break, (void *)end);
}

int
main(void)
{
#if defined(__aarch64__)
    CHECK(resize(0) == UINTPTR_MAX && errno == ENOSYS);
#else
    const uintptr_t page = (uintptr_t)getpagesize();
    const uintptr_t base = resize(0);
    CHECK(base != 0 && base != UINTPTR_MAX && base % page == 0);
    CHECK(resize(base + page + 1) == base + 2 * page);
    volatile unsigned char *heap = (volatile unsigned char *)base;
    CHECK(heap[0] == 0 && heap[2 * page - 1] == 0);
    heap[0] = 0x31;
    heap[2 * page - 1] = 0x48;

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(resize(0) == base + 2 * page && heap[0] == 0x31);
        heap[0] = 0x22;
        CHECK(resize(base + 1) == base + page);
        CHECK(resize(base + 3 * page) == base + 3 * page);
        CHECK(heap[0] == 0x22 && heap[2 * page - 1] == 0 && heap[2 * page] == 0);
        heap[2 * page] = 0x49;
        CHECK(resize(base) == base);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(resize(0) == base + 2 * page);
    CHECK(resize(UINT64_C(0x9000000000000000)) == UINTPTR_MAX && errno == ENOMEM);
    CHECK(resize(0) == base + 2 * page && heap[0] == 0x31 && heap[2 * page - 1] == 0x48);
    CHECK(resize(base) == base && resize(0) == base);
#endif
    puts("break probe passed");
    return 0;
}
