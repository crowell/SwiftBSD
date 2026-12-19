// Measure actual syscall execution on independent FreeBSD processes. The
// parent starts workers behind a pipe gate and samples per-core CPU states
// before and after identity, credential and clock copyout calls.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "SMP syscall failure at line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { ITERATIONS = 60000, RES_ITERATIONS = 12000 };
static int cpus, core_mib[2], total_mib[2];

static int
resolution(int mode, struct timespec *output)
{
    return mode == 6 || mode == 8 ? (int)syscall(SYS_clock_getres, CLOCK_MONOTONIC, output)
                     : clock_getres(CLOCK_MONOTONIC, output);
}

static int
time_query(int mode, struct timespec *output)
{
    if (mode == 9) return clock_gettime(CLOCK_MONOTONIC, output);
    if (mode == 10) return (int)syscall(SYS_clock_gettime, CLOCK_MONOTONIC, output);
    return resolution(mode, output);
}

static int
valid_time(int mode, const struct timespec *value)
{
    return value->tv_sec >= 0 && value->tv_nsec >= 0 && value->tv_nsec < 1000000000 &&
        (mode >= 9 || (value->tv_sec == 0 && value->tv_nsec > 0));
}

struct sample {
    unsigned long core[4][CPUSTATES];
    unsigned long total[CPUSTATES];
    uint64_t fast[4];
    int has_fast;
    uint64_t usec;
};

struct interval {
    uint64_t start, end;
    int id;
};

static uint64_t
microseconds(void)
{
    struct timespec ts;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return ts.tv_sec * 1000000ULL + ts.tv_nsec / 1000;
}

static void
sample(struct sample *s)
{
    struct timespec ts;
    size_t len = sizeof(s->core[0]) * cpus;
    size_t want = len;
    CHECK(sysctl(core_mib, 2, s->core, &len, NULL, 0) == 0 && len == want);
    len = sizeof(s->total);
    CHECK(sysctl(total_mib, 2, s->total, &len, NULL, 0) == 0 && len == sizeof(s->total));
    len = sizeof(s->fast);
    int rc = sysctlbyname("kern.swiftbsd.smp_fastcalls", s->fast, &len, NULL, 0);
    s->has_fast = rc == 0;
    CHECK((s->has_fast && len == sizeof(uint64_t) * cpus) ||
        (!s->has_fast && errno == ENOENT));
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    s->usec = ts.tv_sec * 1000000ULL + ts.tv_nsec / 1000;
}

static void
worker(int id, int gate, int ready, pid_t parent, int mode, char *cow,
    char *stack_cow, int report)
{
    cpuset_t set, got;
    char token = 0;
    CPU_ZERO(&set);
    CPU_SET(id, &set);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(set), &set) == 0);
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(got), &got) == 0);
    CHECK(CPU_CMP(&set, &got) == 0);
    uid_t real_uid = (uid_t)(1100 + id), effective_uid = (uid_t)(2100 + id);
    gid_t real_gid = (gid_t)(3100 + id), effective_gid = (gid_t)(4100 + id);
    char *cross = NULL;
    if (mode >= 3) {
        if (mode >= 5) {
            // The parent owns this page across fork. AP copyout must reject
            // COW and let the BSP split it with normal clock_getres semantics.
            CHECK(cow != NULL && cow[0] == 0x5a);
            CHECK(time_query(mode, (struct timespec *)cow) == 0);
            struct timespec check;
            memcpy(&check, cow, sizeof(check));
            CHECK(valid_time(mode, &check));
            // The first page is now private, but the second still belongs
            // to the parent. A spanning copyout must fall back and split it.
            CHECK(time_query(mode, (struct timespec *)(cow + 4096 - 8)) == 0);
            memcpy(&check, cow + 4096 - 8, sizeof(check));
            CHECK(valid_time(mode, &check));

            cross = mmap(NULL, 8192, PROT_READ | PROT_WRITE,
                         MAP_ANON | MAP_PRIVATE, -1, 0);
            CHECK(cross != MAP_FAILED);
            memset(cross, 0x5a, 8192);
            CHECK(time_query(mode, (struct timespec *)(cross + 4096 - 8)) == 0);
            memcpy(&check, cross + 4096 - 8, sizeof(check));
            CHECK(valid_time(mode, &check));

            char *missing = mmap(NULL, 8192, PROT_READ | PROT_WRITE,
                                 MAP_ANON | MAP_PRIVATE, -1, 0);
            CHECK(missing != MAP_FAILED);
            memset(missing, 0x5a, 4096);
            CHECK(munmap(missing + 4096, 4096) == 0);
            errno = 0;
            // Stock FreeBSD's direct libc clock_gettime can write through
            // vDSO in user mode, raising SIGSEGV on this invalid span.
            // Exercise the syscall ABI for the EFAULT comparison.
            CHECK((mode >= 9 ? (int)syscall(SYS_clock_gettime, CLOCK_MONOTONIC,
                (struct timespec *)(missing + 4096 - 8)) :
                time_query(mode, (struct timespec *)(missing + 4096 - 8))) == -1 && errno == EFAULT);
            int partial = 0;
            for (int i = 0; i < 8; i++) partial |= missing[4096 - 8 + i] != (char)0x5a;
            printf("missing-page-partial=%d\n", partial);
            CHECK(munmap(missing, 4096) == 0);

            char path[] = "/tmp/smpsys.XXXXXX";
            int file = mkstemp(path);
            CHECK(file >= 0 && unlink(path) == 0);
            CHECK(ftruncate(file, 4096) == 0);
            char *shared = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
            char *other = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
            if (shared == MAP_FAILED || other == MAP_FAILED) {
                // The small SINGLE_USER base kernel has no file mmap. The
                // packaged kernel and stock FreeBSD must exercise this case.
                int mapping_errno = errno;
                CHECK(mapping_errno == EINVAL || mapping_errno == ENODEV);
                if (shared != MAP_FAILED) CHECK(munmap(shared, 4096) == 0);
                if (other != MAP_FAILED) CHECK(munmap(other, 4096) == 0);
                puts("file-backed MAP_SHARED unavailable");
            } else {
                memset(shared, 0x5a, 4096);
                CHECK(time_query(mode, (struct timespec *)shared) == 0);
                memcpy(&check, other, sizeof(check));
                CHECK(valid_time(mode, &check));
                CHECK(munmap(other, 4096) == 0 && munmap(shared, 4096) == 0);
                puts("file-backed MAP_SHARED verified");
            }
            CHECK(close(file) == 0);
            if (mode >= 7) {
                uint64_t fast[4];
                size_t size = sizeof(fast);
                if (sysctlbyname("kern.swiftbsd.smp_fastcalls", fast, &size, NULL, 0) == 0) {
                    // The main stack is a reserved VM interval. Fixed mmap
                    // must never install a file or shared frame over it.
                    errno = 0;
                    CHECK(mmap(stack_cow, 4096, PROT_READ | PROT_WRITE,
                        MAP_FIXED | MAP_ANON | MAP_PRIVATE, -1, 0) == MAP_FAILED && errno == EINVAL);
                    puts("main-stack MAP_FIXED rejected");
                } else CHECK(errno == ENOENT);
            }
        } else {
            CHECK(setresgid(real_gid, effective_gid, 0) == 0);
            CHECK(setresuid(real_uid, effective_uid, 0) == 0);
        }
    }
    int sink = mode == 2 ? open("/dev/null", O_WRONLY) : -1;
    if (mode == 2) CHECK(sink >= 0);
    struct timespec stack_output;
    memset(&stack_output, 0, sizeof(stack_output));
    struct timespec *output = mode >= 7 ? &stack_output : NULL;
    if (mode >= 5 && mode < 7) {
        output = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        CHECK(output != MAP_FAILED);
        memset(output, 0, 4096);
    }
    pid_t self = getpid();
    if (mode >= 7) {
        CHECK(stack_cow != NULL && stack_cow[0] == 0x5a);
        CHECK(time_query(mode, (struct timespec *)stack_cow) == 0);
        puts("main-stack fork copyout verified");
    }
    if (mode >= 9) {
        struct timespec check;
        errno = 0;
        CHECK((int)syscall(SYS_clock_gettime, -1, &check) == -1 && errno == EINVAL);
        errno = 0;
        CHECK((int)syscall(SYS_clock_gettime, CLOCK_MONOTONIC,
            (struct timespec *)(uintptr_t)1) == -1 && errno == EFAULT);
    }
    int iterations = mode >= 5 ? RES_ITERATIONS : mode >= 3 ? ITERATIONS / 2 : ITERATIONS;
    // All workers finish setup before the parent releases this gate. The
    // measured loop excludes COW, file-mapping and process-start overhead.
    CHECK(write(ready, "r", 1) == 1);
    CHECK(read(gate, &token, 1) == 0);
    struct interval interval = { .start = microseconds(), .id = id };
    struct timespec previous = {0, 0};
    for (int i = 0; i < iterations; i++) {
        errno = EBUSY;
        if (mode >= 5) {
            struct timespec *target = mode >= 7 ? output :
                (i & 1 ? (struct timespec *)(cross + 4096 - 8) : output);
            CHECK(time_query(mode, target) == 0);
            CHECK(valid_time(mode, target));
            if (mode >= 9) {
                CHECK(target->tv_sec > previous.tv_sec ||
                    (target->tv_sec == previous.tv_sec && target->tv_nsec >= previous.tv_nsec));
                previous = *target;
            }
        } else if (mode >= 3) {
            if (mode == 3) {
                CHECK(getuid() == real_uid && geteuid() == effective_uid);
                CHECK(getgid() == real_gid && getegid() == effective_gid);
            } else {
                CHECK(syscall(SYS_getuid) == real_uid && syscall(SYS_geteuid) == effective_uid);
                CHECK(syscall(SYS_getgid) == real_gid && syscall(SYS_getegid) == effective_gid);
            }
        } else if (mode != 0) {
            CHECK(syscall(SYS_getpid) == self);
            CHECK(syscall(SYS_getppid) == parent);
        } else {
            CHECK(getpid() == self);
            CHECK(getppid() == parent);
        }
        CHECK(errno == EBUSY);
        if (mode == 2 && i % 256 == 0) CHECK(write(sink, &token, 1) == 1);
    }
    interval.end = microseconds();
    CHECK(interval.end > interval.start);
    CHECK(write(report, &interval, sizeof(interval)) == sizeof(interval));
    if (mode == 2) CHECK(close(sink) == 0);
    if (mode >= 5 && mode < 7) CHECK(munmap(output, 4096) == 0);
    if (cross != NULL) CHECK(munmap(cross, 8192) == 0);
    _exit(id + 1);
}

static void
run(int count, int mode)
{
    int gate[2], ready[2], reports[2], status;
    pid_t children[4], parent = getpid();
    struct sample a, b;
    char *cow = NULL;
    char *stack_cow = NULL;
    if (mode >= 7) {
        char *buffer = __builtin_alloca(3 * 4096);
        stack_cow = (char *)((((uintptr_t)buffer + 4095) & ~(uintptr_t)4095) + 4096);
        memset(stack_cow, 0x5a, 16);
    }
    if (mode >= 5) {
        cow = mmap(NULL, 8192, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        CHECK(cow != MAP_FAILED);
        memset(cow, 0x5a, 8192);
    }
    uint64_t system = 0;
    char token = 0;
    CHECK(pipe(gate) == 0 && pipe(ready) == 0 && pipe(reports) == 0);
    for (int i = 0; i < count; i++) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0 && close(reports[0]) == 0);
            worker(i, gate[0], ready[1], parent, mode, cow, stack_cow, reports[1]);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0 && close(reports[1]) == 0);
    for (int i = 0; i < count; i++) CHECK(read(ready[0], &token, 1) == 1);
    CHECK(close(ready[0]) == 0);
    sample(&a);
    CHECK(close(gate[1]) == 0);
    for (int i = 0; i < count; i++) {
        struct rusage ru;
        CHECK(wait4(children[i], &status, 0, &ru) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == i + 1);
        system += ru.ru_stime.tv_sec * 1000000ULL + ru.ru_stime.tv_usec;
    }
    sample(&b);
    uint64_t first = UINT64_MAX, last = 0, overlap_start = 0, overlap_end = UINT64_MAX;
    int seen = 0;
    for (int i = 0; i < count; i++) {
        struct interval interval;
        CHECK(read(reports[0], &interval, sizeof(interval)) == sizeof(interval));
        CHECK(interval.id >= 0 && interval.id < count && !(seen & (1 << interval.id)));
        seen |= 1 << interval.id;
        first = interval.start < first ? interval.start : first;
        last = interval.end > last ? interval.end : last;
        overlap_start = interval.start > overlap_start ? interval.start : overlap_start;
        overlap_end = interval.end < overlap_end ? interval.end : overlap_end;
    }
    CHECK(close(reports[0]) == 0 && seen == (1 << count) - 1 && last > first);
    if (cow != NULL) {
        for (int i = 0; i < 16; i++) CHECK(cow[i] == (char)0x5a);
        for (int i = 4096 - 8; i < 4096 + 8; i++) CHECK(cow[i] == (char)0x5a);
        CHECK(munmap(cow, 8192) == 0);
    }
    if (stack_cow != NULL) {
        for (int i = 0; i < 16; i++) CHECK(stack_cow[i] == (char)0x5a);
    }
    CHECK(b.usec > a.usec);
    printf("worker intervals mode=%d workers=%d loop-span-us=%ju overlap-us=%ju\n",
        mode, count, (uintmax_t)(last - first),
        (uintmax_t)(overlap_end > overlap_start ? overlap_end - overlap_start : 0));
    printf("syscall SMP variant=%s workers=%d calls=%d wall-us=%ju system-us=%ju\n",
        mode == 0 ? "direct" : mode == 1 ? "indirect" :
        mode == 2 ? "mixed" : mode == 3 ? "cred-direct" : mode == 4 ? "cred-indirect" :
        mode == 5 ? "res-direct" : mode == 6 ? "res-indirect" :
        mode == 7 ? "res-stack-direct" : mode == 8 ? "res-stack-indirect" :
        mode == 9 ? "time-direct" : "time-indirect",
        count, (mode >= 5 ? RES_ITERATIONS : 2 * ITERATIONS) * count,
        (uintmax_t)(b.usec - a.usec), (uintmax_t)system);
    for (int i = 0; i <= cpus; i++) {
        unsigned long *before = i == cpus ? a.total : a.core[i];
        unsigned long *after = i == cpus ? b.total : b.core[i];
        printf("ticks %d", i);
        for (int j = 0; j < CPUSTATES; j++) {
            CHECK(after[j] >= before[j]);
            printf(" %lu", after[j] - before[j]);
        }
        putchar('\n');
    }
    if (a.has_fast) {
        CHECK(b.has_fast);
        uint64_t ap_calls = 0;
        printf("fastcalls");
        for (int i = 0; i < cpus; i++) {
            CHECK(b.fast[i] >= a.fast[i]);
            uint64_t delta = b.fast[i] - a.fast[i];
            printf(" %ju", (uintmax_t)delta);
            if (i > 0) ap_calls += delta;
        }
        putchar('\n');
        if (count > 1) CHECK(ap_calls > 0);
    }
}

static void
clock_burst_transitions(void)
{
    uint64_t before[4], after[4];
    size_t size = sizeof(before);
    int private_counter = sysctlbyname("kern.swiftbsd.smp_fastcalls", before, &size, NULL, 0) == 0;
    CHECK((private_counter && size == sizeof(uint64_t) * cpus) ||
        (!private_counter && errno == ENOENT));
    struct timespec result;
    for (int i = 0; i < 64; i++) CHECK(clock_getres(CLOCK_MONOTONIC, &result) == 0);
    result.tv_sec = 0x5a5a5a5a;
    result.tv_nsec = 0x5a5a5a5a;
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(clock_getres(CLOCK_MONOTONIC, &result) == 0);
        CHECK(result.tv_sec == 0 && result.tv_nsec > 0);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(result.tv_sec == 0x5a5a5a5a && result.tv_nsec == 0x5a5a5a5a);
    for (int i = 0; i < 32; i++) CHECK(clock_getres(CLOCK_MONOTONIC, &result) == 0);
    errno = 0;
    CHECK(clock_getres(CLOCK_MONOTONIC, (struct timespec *)(uintptr_t)1) == -1 && errno == EFAULT);
    CHECK(clock_getres(CLOCK_MONOTONIC, &result) == 0);
    if (private_counter) {
        size = sizeof(after);
        CHECK(sysctlbyname("kern.swiftbsd.smp_fastcalls", after, &size, NULL, 0) == 0);
        CHECK(size == sizeof(uint64_t) * cpus);
        if (cpus > 1) CHECK(after[0] >= before[0] + 75);
    }
    puts("clock-burst fork/COW/EFAULT transitions verified");
}

#if defined(__aarch64__)
static volatile sig_atomic_t time_signal_seen;

static void
time_signal(int signal)
{
    (void)signal;
    time_signal_seen = 1;
}

static void
time_burst_transitions(void)
{
    uint64_t before[4], after[4];
    size_t size = sizeof(before);
    int private_counter = sysctlbyname("kern.swiftbsd.smp_fastcalls", before, &size, NULL, 0) == 0;
    CHECK((private_counter && size == sizeof(uint64_t) * cpus) ||
        (!private_counter && errno == ENOENT));
    struct timespec result;
    for (int i = 0; i < 64; i++) CHECK(clock_gettime(CLOCK_MONOTONIC, &result) == 0);
    result.tv_sec = 0x5a5a5a5a;
    result.tv_nsec = 0x5a5a5a5a;
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(clock_gettime(CLOCK_MONOTONIC, &result) == 0);
        CHECK(valid_time(9, &result));
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(result.tv_sec == 0x5a5a5a5a && result.tv_nsec == 0x5a5a5a5a);
    for (int i = 0; i < 32; i++) CHECK((int)syscall(SYS_clock_gettime,
        CLOCK_MONOTONIC, &result) == 0 && valid_time(10, &result));
    errno = 0;
    CHECK((int)syscall(SYS_clock_gettime, CLOCK_MONOTONIC,
        (struct timespec *)(uintptr_t)1) == -1 && errno == EFAULT);
    struct sigaction action, old;
    memset(&action, 0, sizeof(action));
    action.sa_handler = time_signal;
    CHECK(sigemptyset(&action.sa_mask) == 0);
    CHECK(sigaction(SIGUSR1, &action, &old) == 0);
    CHECK(kill(getpid(), SIGUSR1) == 0 && time_signal_seen == 1);
    for (int i = 0; i < 32; i++) CHECK(clock_gettime(CLOCK_MONOTONIC, &result) == 0);
    CHECK(sigaction(SIGUSR1, &old, NULL) == 0);
    if (private_counter) {
        size = sizeof(after);
        CHECK(sysctlbyname("kern.swiftbsd.smp_fastcalls", after, &size, NULL, 0) == 0);
        CHECK(size == sizeof(uint64_t) * cpus);
        if (cpus > 1) CHECK(after[0] >= before[0] + 100);
    }
    puts("monotonic-burst fork/COW/EFAULT/signal transitions verified");
}
#endif

int
main(void)
{
    size_t len = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &len, NULL, 0) == 0 && len == sizeof(cpus));
    CHECK(cpus == 1 || cpus == 2 || cpus == 4);
    len = 2;
    CHECK(sysctlnametomib("kern.cp_times", core_mib, &len) == 0 && len == 2);
    len = 2;
    CHECK(sysctlnametomib("kern.cp_time", total_mib, &len) == 0 && len == 2);
    printf("syscall SMP cpus=%d\n", cpus);
    // These two transition checks compare the CPU 0 fast-call counter.
    // Independent scheduling can start the unpinned parent on any CPU.
    cpuset_t original, boot;
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(original), &original) == 0);
    CPU_ZERO(&boot);
    CPU_SET(0, &boot);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(boot), &boot) == 0);
    CHECK(sched_getcpu() == 0);
    clock_burst_transitions();
    #if defined(__aarch64__)
    time_burst_transitions();
    #endif
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(original), &original) == 0);
    for (int mode = 0; mode <= (
#if defined(__aarch64__)
        10
#else
        8
#endif
        ); mode++) {
        run(1, mode);
        if (cpus >= 2) run(2, mode);
        if (cpus >= 4) run(4, mode);
    }
    puts("syscall SMP probe passed");
    return 0;
}
