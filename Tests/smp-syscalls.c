// Measure actual syscall execution on independent FreeBSD processes. The
// parent starts workers behind a pipe gate and samples per-core CPU states
// before and after their indirect syscall(2) getpid/getppid calls.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "SMP syscall failure at line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { ITERATIONS = 60000 };
static int cpus, core_mib[2], total_mib[2];

struct sample {
    unsigned long core[4][CPUSTATES];
    unsigned long total[CPUSTATES];
    uint64_t fast[4];
    int has_fast;
    uint64_t usec;
};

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
worker(int id, int gate, int ready, pid_t parent, int mode)
{
    cpuset_t set, got;
    char token;
    CPU_ZERO(&set);
    CPU_SET(id, &set);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(set), &set) == 0);
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(got), &got) == 0);
    CHECK(CPU_CMP(&set, &got) == 0);
    CHECK(write(ready, "r", 1) == 1);
    CHECK(read(gate, &token, 1) == 0);
    uid_t real_uid = (uid_t)(1100 + id), effective_uid = (uid_t)(2100 + id);
    gid_t real_gid = (gid_t)(3100 + id), effective_gid = (gid_t)(4100 + id);
    if (mode >= 3) {
        CHECK(setresgid(real_gid, effective_gid, 0) == 0);
        CHECK(setresuid(real_uid, effective_uid, 0) == 0);
    }
    int sink = mode == 2 ? open("/dev/null", O_WRONLY) : -1;
    if (mode == 2) CHECK(sink >= 0);
    pid_t self = getpid();
    int iterations = mode >= 3 ? ITERATIONS / 2 : ITERATIONS;
    for (int i = 0; i < iterations; i++) {
        errno = EBUSY;
        if (mode >= 3) {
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
    if (mode == 2) CHECK(close(sink) == 0);
    _exit(id + 1);
}

static void
run(int count, int mode)
{
    int gate[2], ready[2], status;
    pid_t children[4], parent = getpid();
    struct sample a, b;
    uint64_t system = 0;
    char token;
    CHECK(pipe(gate) == 0 && pipe(ready) == 0);
    for (int i = 0; i < count; i++) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0);
            worker(i, gate[0], ready[1], parent, mode);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0);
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
    CHECK(b.usec > a.usec);
    printf("syscall SMP variant=%s workers=%d calls=%d wall-us=%ju system-us=%ju\n",
        mode == 0 ? "direct" : mode == 1 ? "indirect" :
        mode == 2 ? "mixed" : mode == 3 ? "cred-direct" : "cred-indirect",
        count, 2 * ITERATIONS * count,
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
    for (int mode = 0; mode <= 4; mode++) {
        run(1, mode);
        if (cpus >= 2) run(2, mode);
        if (cpus >= 4) run(4, mode);
    }
    puts("syscall SMP probe passed");
    return 0;
}
