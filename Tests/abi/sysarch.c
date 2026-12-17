#include <sys/types.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <machine/sysarch.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "sysarch line %d: %s, errno %d\n", __LINE__, #expr, errno); \
    return 1; \
} } while (0)

#if defined(__aarch64__)
// A page in this read-only test binary. Calling the first instruction
// enters through BTI c. The second is an ordinary MOV, followed by RET.
static const uint32_t targets[1024] __attribute__((aligned(4096), used)) = {
    0xd503245f, 0x528000e0, 0xd65f03c0, 0xaec42f71
};

static int
entry(void *code)
{
    int status;
    pid_t child = fork();
    if (child == 0) {
        int (*fn)(void) = code;
        _exit(fn() == 7 ? 0 : 1);
    }
    if (child < 0 || waitpid(child, &status, 0) != child)
        return -1;
    if (status == 0) return 0;
    return WIFSIGNALED(status) && WTERMSIG(status) == SIGILL ? 1 : -1;
}
#endif

int
main(int argc, char **argv)
{
    CHECK(sysarch(0x7fff, NULL) == -1 && errno == EINVAL);
#if defined(__amd64__)
    uintptr_t base = 0, tls = 0;
    CHECK(sysarch(AMD64_GET_FSBASE, NULL) == -1 && errno == EFAULT);
    CHECK(sysarch(AMD64_GET_FSBASE, &base) == 0 && base != 0);
    CHECK(sysarch(AMD64_GET_TLSBASE, &tls) == 0 && tls == base);
    CHECK(sysarch(AMD64_SET_FSBASE, &base) == 0);
#else
    unsigned long vl = 0, features = 0;
    int reference = getenv("STOCK_FREEBSD_TEST") != NULL;
    int sve = sysarch(ARM64_GET_SVE_VL, &vl);
    CHECK((sve == -1 && errno == EINVAL && vl == 0) ||
        (reference && sve == 0 && vl >= 16 && vl <= 256 && vl % 16 == 0));
    CHECK(sysarch(ARM64_GUARD_PAGE, NULL) == -1 && errno == EFAULT);
    struct arm64_guard_page_args args = {UINTPTR_MAX, 0};
    CHECK(sysarch(ARM64_GUARD_PAGE, &args) == 0);
    args.len = 2;
    CHECK(sysarch(ARM64_GUARD_PAGE, &args) == -1 && errno == EINVAL);
    CHECK(elf_aux_info(AT_HWCAP2, &features, sizeof(features)) == 0);
    int fd = open(argv[0], O_RDONLY);
    CHECK(fd >= 0);
    uint32_t sample[4];
    off_t offset = 0;
    for (;;) {
        CHECK(pread(fd, sample, sizeof(sample), offset) == sizeof(sample));
        if (memcmp(targets, sample, sizeof(sample)) == 0)
            break;
        offset += 4096;
    }
    const int rx = PROT_READ | PROT_EXEC;
    char *page = mmap(NULL, 4096, rx, MAP_PRIVATE, fd, offset);
    CHECK(page != MAP_FAILED && entry(page + 4) == 0);
    args.addr = (uintptr_t)page + 4095;
    args.len = 1;
    CHECK(sysarch(ARM64_GUARD_PAGE, &args) == 0);
    CHECK(entry(page) == 0);
    int bti = entry(page + 4);
    CHECK(bti >= 0 && (bti || !(features & (1UL << 17))));
    CHECK(mprotect(page, 4096, PROT_NONE) == 0 && mprotect(page, 4096, rx) == 0);
    CHECK(entry(page + 4) == bti);
    CHECK(munmap(page, 4096) == 0);
    CHECK(mmap(page, 4096, PROT_NONE, MAP_GUARD | MAP_FIXED | MAP_EXCL, -1, 0) == page);
    CHECK(mmap(page, 4096, rx, MAP_PRIVATE | MAP_FIXED, fd, offset) == page);
    CHECK(entry(page + 4) == 0);
    CHECK(munmap(page, 4096) == 0 && close(fd) == 0);
    printf("guarded branch enforcement %d, SVE vector bytes %lu\n", bti, vl);
#endif
    puts("sysarch probe passed");
    return 0;
}
