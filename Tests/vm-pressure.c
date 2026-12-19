// Run in a fresh, single-user guest. The workload has at most five
// long-lived children. Both overcommit and strict reservations are valid.
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <sys/vmmeter.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    exit(1); \
} } while (0)

static uint64_t
counter(const char *name)
{
    uint64_t v;
    size_t len = sizeof(v);
    CHECK(sysctlbyname(name, &v, &len, NULL, 0) == 0 && len == sizeof(v));
    return v;
}

/* FreeBSD 15.2 GENERIC accepts legacy four-byte reads on both architectures. */
static void
check_compat(const char *name)
{
    uint32_t low;
    size_t len = 0;
    CHECK(sysctlbyname(name, NULL, &len, NULL, 0) == 0 && len == sizeof(uint64_t));
    uint64_t before = counter(name);
    len = sizeof(low);
    CHECK(sysctlbyname(name, &low, &len, NULL, 0) == 0 && len == sizeof(low));
    CHECK((uint32_t)(low - before) <= counter(name) - before);
}

static void
report(const char *stage)
{
    struct vmtotal t;
    int mib[] = { CTL_VM, 1 };
    size_t len = 0;
    unsigned char partial[7];

    CHECK(sysctl(mib, 2, NULL, &len, NULL, 0) == 0 && len == sizeof(t) && len == 88);
    CHECK(sysctl(mib, 2, &t, &len, NULL, 0) == 0 && len == sizeof(t));
    CHECK(t.t_rq >= 1 && t.t_vm > 0 && t.t_rm > 0);
    len = sizeof(partial);
    CHECK(sysctl(mib, 2, partial, &len, NULL, 0) == -1 && errno == ENOMEM);
    CHECK(len == sizeof(partial));
    len = sizeof(t);
    CHECK(sysctlbyname("vm.vmtotal", &t, &len, NULL, 0) == 0 && len == sizeof(t));
    CHECK(t.t_rq >= 1 && t.t_vm >= t.t_avm && t.t_rm >= t.t_arm);
    CHECK(t.t_vm >= t.t_vmshr && t.t_rm >= t.t_rmshr);
    printf("%s vm=%ju real=%ju shared=%ju free=%ju run=%d sleep=%d reserved=%ju\n",
        stage, (uintmax_t)t.t_vm, (uintmax_t)t.t_rm, (uintmax_t)t.t_rmshr,
        (uintmax_t)t.t_free, t.t_rq, t.t_sl, (uintmax_t)counter("vm.swap_reserved"));
}

static void
reap(pid_t child)
{
    int status;
    CHECK(child > 0 && waitpid(child, &status, 0) == child && status == 0);
}

static void
check_variants(void)
{
    uint64_t vf = counter("vm.stats.vm.v_vforks");
    uint64_t vp = counter("vm.stats.vm.v_vforkpages");
    pid_t child = vfork();
    if (child == 0)
        _exit(0);
    reap(child);
    CHECK(counter("vm.stats.vm.v_vforks") == vf + 1);
    CHECK(counter("vm.stats.vm.v_vforkpages") > vp);

    uint64_t rf = counter("vm.stats.vm.v_rforks");
    uint64_t rp = counter("vm.stats.vm.v_rforkpages");
    child = rfork(RFPROC | RFCFDG);
    if (child == 0)
        _exit(0);
    reap(child);
    CHECK(counter("vm.stats.vm.v_rforks") == rf + 1);
    CHECK(counter("vm.stats.vm.v_rforkpages") > rp);
}

enum workload { UNTOUCHED, TOUCHED, RELEASED };

static void
pressure(enum workload mode)
{
    const size_t size = 32 << 20;
    const uint64_t before = counter("vm.swap_reserved");
    unsigned char *p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(p != MAP_FAILED);
    const uint64_t delta = counter("vm.swap_reserved") - before;
    printf("mmap delta=%ju ", (uintmax_t)delta);
    CHECK(delta == size);
    if (mode != UNTOUCHED) {
        for (size_t i = 0; i < size; i += 4096)
            p[i] = 1;
    }
    if (mode == RELEASED)
        CHECK(madvise(p, size, MADV_FREE) == 0);
    report(mode == UNTOUCHED ? "untouched" : mode == TOUCHED ? "touched" : "MADV_FREE");

    uint64_t forks = counter("vm.stats.vm.v_forks");
    uint64_t pages = counter("vm.stats.vm.v_forkpages");
    pid_t children[5];
    int count;
    for (count = 0; count < 5; count++) {
        children[count] = fork();
        if (children[count] == -1) {
            CHECK(errno == ENOMEM);
            break;
        }
        if (children[count] == 0) {
            sleep(30);
            _exit(0);
        }
    }
    CHECK(count > 0);
    const uint64_t fork_delta = counter("vm.stats.vm.v_forks") - forks;
    const uint64_t final_pages = counter("vm.stats.vm.v_forkpages");
    printf("children=%d forks=+%ju forkpages=+%ju ", count, (uintmax_t)fork_delta,
        (uintmax_t)(final_pages - pages));
    CHECK(fork_delta == (uint64_t)count && final_pages > pages);
    report(count < 5 ? "ENOMEM" : "success");
    CHECK(munmap(p, size) == 0);
    pid_t child = fork();
    if (child == 0)
        _exit(0);
    reap(child);
    for (int i = 0; i < count; i++) {
        int status;
        CHECK(kill(children[i], SIGKILL) == 0);
        CHECK(waitpid(children[i], &status, 0) == children[i] && WIFSIGNALED(status));
    }
    report("reaped");
}

int
main(void)
{
    CHECK(getpagesize() == 4096);
    uint64_t calls = counter("vm.stats.sys.v_syscall");
    uint64_t switches = counter("vm.stats.sys.v_swtch");
    uint64_t faults = counter("vm.stats.vm.v_vm_faults");
    uint64_t traps = counter("vm.stats.sys.v_trap");
    report("start");
    pressure(UNTOUCHED);
    pressure(TOUCHED);
    pressure(RELEASED);
    check_variants();
    uint64_t final_calls = counter("vm.stats.sys.v_syscall");
    uint64_t final_switches = counter("vm.stats.sys.v_swtch");
    uint64_t final_faults = counter("vm.stats.vm.v_vm_faults");
    uint64_t final_traps = counter("vm.stats.sys.v_trap");
    CHECK(final_calls > calls && final_switches > switches);
    CHECK(final_faults > faults && final_traps > traps);
    printf("events syscalls=+%ju switches=+%ju faults=+%ju traps=+%ju\n",
        (uintmax_t)(final_calls - calls), (uintmax_t)(final_switches - switches),
        (uintmax_t)(final_faults - faults), (uintmax_t)(final_traps - traps));

    check_compat("vm.stats.sys.v_syscall");
    check_compat("vm.stats.sys.v_intr");
    check_compat("vm.stats.vm.v_forks");
    check_compat("vm.stats.vm.v_swappgsin");
    check_compat("vm.stats.vm.v_vm_faults");

    /* Timer preemption can be absent from v_intr on FreeBSD amd64. */
    uint64_t interrupts = counter("vm.stats.sys.v_intr");
    volatile unsigned sum = 0;
    for (unsigned i = 0; i < 25000000; i++)
        sum += i;
    uint64_t final_interrupts = counter("vm.stats.sys.v_intr");
    CHECK(final_interrupts >= interrupts);
    printf("events busy loop interrupts=+%ju\n", (uintmax_t)(final_interrupts - interrupts));
    puts("VM pressure passed");
    return 0;
}
