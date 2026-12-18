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

#if defined(__amd64__)
#include <pthread.h>
#include <sched.h>

static volatile uint64_t initial = 0xabcdef, alternate = 0x12345678;
static volatile sig_atomic_t delivered;

static uint64_t
read_gs(void)
{
    uint64_t word;
    __asm__ volatile("movq %%gs:0, %0" : "=r"(word) : : "memory");
    return word;
}

static void
handler(int sig)
{
    uintptr_t other = (uintptr_t)&alternate;
    if (sig == SIGUSR1 && read_gs() == initial &&
        sysarch(AMD64_SET_GSBASE, &other) == 0 && read_gs() == alternate)
        delivered = 1;
}

static void *
worker(void *unused)
{
    uintptr_t inherited, other = (uintptr_t)&alternate;
    if (sysarch(AMD64_GET_GSBASE, &inherited) != 0 ||
        inherited != (uintptr_t)&initial || read_gs() != initial ||
        sysarch(AMD64_SET_GSBASE, &other) != 0)
        return (void *)1;
    for (int i = 0; i < 8; i++) {
        if (sched_yield() != 0 || read_gs() != alternate)
            return (void *)1;
    }
    return NULL;
}
#elif defined(__aarch64__)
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
    uintptr_t saved, current, first = (uintptr_t)&initial, invalid = UINTPTR_MAX;
    CHECK(sysarch(AMD64_GET_GSBASE, NULL) == -1 && errno == EFAULT);
    CHECK(sysarch(AMD64_SET_GSBASE, NULL) == -1 && errno == EFAULT);
    CHECK(sysarch(AMD64_GET_GSBASE, &saved) == 0);
    CHECK(sysarch(AMD64_SET_GSBASE, &first) == 0 && read_gs() == initial);
    CHECK(sysarch(AMD64_SET_GSBASE, &invalid) == -1 && errno == EINVAL);
    CHECK(sysarch(AMD64_GET_GSBASE, &current) == 0 && current == first);
    CHECK(sysarch(AMD64_GET_FSBASE, &current) == 0 && current == base);

    CHECK(signal(SIGUSR1, handler) != SIG_ERR && raise(SIGUSR1) == 0);
    CHECK(delivered && read_gs() == initial);
    int status;
    pid_t child = fork();
    if (child == 0)
        _exit(read_gs() != initial || sysarch(AMD64_SET_GSBASE, &saved) != 0);
    CHECK(child > 0 && waitpid(child, &status, 0) == child && status == 0);
    CHECK(read_gs() == initial);

    pthread_t thread;
    void *result;
    CHECK(pthread_create(&thread, NULL, worker, NULL) == 0);
    for (int i = 0; i < 8; i++)
        CHECK(sched_yield() == 0 && read_gs() == initial);
    CHECK(pthread_join(thread, &result) == 0 && result == NULL);
    CHECK(read_gs() == initial);
    CHECK(sysarch(AMD64_SET_GSBASE, &saved) == 0);
    CHECK(sysarch(AMD64_GET_GSBASE, &current) == 0 && current == saved);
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
