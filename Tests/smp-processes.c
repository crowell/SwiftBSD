// Compare the same total work with one, two and four ordinary forked
// workers. A shared gate keeps process creation out of the timed interval.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "SMP process failure at line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

static int mib[2], aggregate[2], cpus;
static volatile uint64_t pages[16][512] __aligned(4096);

struct sample {
    unsigned long core[4][CPUSTATES];
    unsigned long total[CPUSTATES];
    uint64_t usec;
};

static void
sample(struct sample *s)
{
    struct timespec ts;
    size_t bytes = sizeof(s->core[0]) * cpus;
    size_t len = bytes;
    CHECK(sysctl(mib, 2, s->core, &len, NULL, 0) == 0 && len == bytes);
    len = sizeof(s->total);
    CHECK(sysctl(aggregate, 2, s->total, &len, NULL, 0) == 0 && len == sizeof(s->total));
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    s->usec = ts.tv_sec * 1000000ULL + ts.tv_nsec / 1000;
}

static void
worker(int id, int count, int pinned, int gate, int ready)
{
    char token;
    if (pinned) {
        cpuset_t set, got;
        CPU_ZERO(&set);
        CPU_SET(id, &set);
        CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(set), &set) == 0);
        CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(got), &got) == 0);
        CHECK(CPU_CMP(&set, &got) == 0);
    }
    CHECK(write(ready, "r", 1) == 1);
    CHECK(read(gate, &token, 1) == 0);

    // Every child inherits the same virtual addresses and initial physical
    // pages. Fault private copies after release and verify them across
    // preemptions, syscalls, migrations and sibling exits.
    const uint64_t tag = ((uint64_t)id + 1) << 48;
    for (unsigned i = 0; i < nitems(pages); i++) {
        CHECK(pages[i][0] == i + 1);
        pages[i][0] = tag + i;
    }
    unsigned mask = 0;
    // Keep each compute interval long enough for several timer slices
    // even with four workers on the faster ARM emulator.
    const unsigned iterations = 64000000 / count;
    for (unsigned k = 1; k <= 4; k++) {
        for (unsigned i = 0; i < iterations; i++)
            pages[0][0] += id + 1;
        int cpu = sched_getcpu();
        CHECK(cpu >= 0 && cpu < cpus && (!pinned || cpu == id));
        mask |= 1u << cpu;
        CHECK(pages[0][0] == tag + k * iterations * (id + 1));
        for (unsigned i = 1; i < nitems(pages); i++)
            CHECK(pages[i][0] == tag + i);
    }
    _exit(mask);
}

static void
run(int count, int pinned)
{
    int gate[2], ready[2], status;
    pid_t children[4];
    struct sample a, b;
    char token;
    uint64_t user = 0;
    unsigned mask = 0;
    CHECK(pipe(gate) == 0 && pipe(ready) == 0);
    for (int i = 0; i < count; i++) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (children[i] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0);
            worker(i, count, pinned, gate[0], ready[1]);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0);
    for (int i = 0; i < count; i++)
        CHECK(read(ready[0], &token, 1) == 1);
    CHECK(close(ready[0]) == 0);
    sample(&a);
    CHECK(close(gate[1]) == 0);
    for (int i = 0; i < count; i++) {
        struct rusage ru;
        CHECK(wait4(children[i], &status, 0, &ru) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) > 0 && WEXITSTATUS(status) < (1 << cpus));
        if (pinned)
            CHECK(WEXITSTATUS(status) == (1 << i));
        mask |= WEXITSTATUS(status);
        user += ru.ru_utime.tv_sec * 1000000ULL + ru.ru_utime.tv_usec;
    }
    sample(&b);
    CHECK(waitpid(-1, &status, WNOHANG) == -1 && errno == ECHILD);
    for (unsigned i = 0; i < nitems(pages); i++)
        CHECK(pages[i][0] == i + 1);

    CHECK(b.usec > a.usec && user > 0);
    printf("processes=%d pinned=%d wall-us=%ju user-us=%ju mask=%u\n",
        count, pinned, (uintmax_t)(b.usec - a.usec), (uintmax_t)user, mask);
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
}

int
main(void)
{
    size_t len = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &len, NULL, 0) == 0 && len == sizeof(cpus));
    CHECK(cpus == 2 || cpus == 4);
    len = 2;
    CHECK(sysctlnametomib("kern.cp_times", mib, &len) == 0 && len == 2);
    len = 2;
    CHECK(sysctlnametomib("kern.cp_time", aggregate, &len) == 0 && len == 2);
    printf("process SMP cpus=%d\n", cpus);
    for (unsigned i = 0; i < nitems(pages); i++)
        pages[i][0] = i + 1;
    for (int n = 1; n <= cpus; n *= 2)
        run(n, 0);
    run(cpus, 1);
    puts("process SMP probe passed");
    return 0;
}
