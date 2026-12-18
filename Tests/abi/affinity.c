// LP64 FreeBSD cpuset and domain policies on a single-vCPU guest.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/domainset.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <errno.h>
#include <sched.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "affinity line %d (%s) errno %d\n", __LINE__, #expr, errno); \
    return 1; } } while (0)

int
main(void)
{
    long tid;
    cpusetid_t base, root, set, current;
    cpuset_t mask;
    domainset_t domains;
    int policy, status;
    // The managed page count can be smaller than the firmware RAM
    // when large ranges are reserved for the kernel or the base image.
    unsigned long ram, managed, bynumber;
    long pages;
    size_t n = sizeof(pages);
    CHECK(sysctlbyname("hw.availpages", &pages, &n, NULL, 0) == 0 && n == sizeof(pages) && pages > 0);
    n = sizeof(ram);
    CHECK(sysctlbyname("hw.realmem", &ram, &n, NULL, 0) == 0 && n == sizeof(ram));
    n = sizeof(managed);
    CHECK(sysctlbyname("hw.physmem", &managed, &n, NULL, 0) == 0 && n == sizeof(managed));
    CHECK(managed == (unsigned long)pages * getpagesize() && ram >= managed && ram % getpagesize() == 0);
    int mib[2] = {CTL_HW, HW_PHYSMEM};
    n = sizeof(bynumber);
    CHECK(sysctl(mib, 2, &bynumber, &n, NULL, 0) == 0 && bynumber == managed);
    mib[1] = HW_REALMEM;
    CHECK(sysctl(mib, 2, &bynumber, &n, NULL, 0) == 0 && bynumber == ram);
    const char *online[] = {"hw.ncpu", "kern.smp.cpus", "kern.smp.cores", "kern.smp.threads_per_core"};
    int count;
    for (size_t i = 0; i < nitems(online); ++i) {
        n = sizeof(count);
        CHECK(sysctlbyname(online[i], &count, &n, NULL, 0) == 0 && n == sizeof(count) && count == 1);
    }
    CHECK(sysctlbyname("kern.smp.active", &count, &n, NULL, 0) == 0 && count == 0);
    int maxid, maxcpus;
    CHECK(sysctlbyname("kern.smp.maxcpus", &maxcpus, &n, NULL, 0) == 0);
    CHECK(sysctlbyname("kern.smp.maxid", &maxid, &n, NULL, 0) == 0 && maxid >= 0 && maxid < maxcpus);
    CHECK(setfib(0) == 0);
    CHECK(setfib(-1) == -1 && errno == EINVAL);
    CHECK(setfib(1) == -1 && errno == EINVAL);
    CHECK(thr_self(&tid) == 0);
    CHECK(cpuset_getid(CPU_LEVEL_ROOT, CPU_WHICH_PID, -1, &root) == 0 && root == 0);
    CHECK(cpuset_getid(CPU_LEVEL_CPUSET, CPU_WHICH_TID, tid, &base) == 0);
    CHECK(cpuset_getid(CPU_LEVEL_WHICH, CPU_WHICH_PID, -1, &current) == -1 && errno == EINVAL);
    CHECK(cpuset_setid(CPU_WHICH_TID, tid, base) == -1 && errno == EINVAL);
    CHECK(cpuset_setid(CPU_WHICH_PID, -1, 0x7fffffff) == -1 && errno == ESRCH);
    CHECK(cpuset(NULL) == -1 && errno == EFAULT);
    CHECK(cpuset(&set) == 0 && set != base && set != root);
    CHECK(cpuset_getid(CPU_LEVEL_CPUSET, CPU_WHICH_PID, getpid(), &current) == 0 && current == set);
    CHECK(cpuset_getid(CPU_LEVEL_WHICH, CPU_WHICH_CPUSET, set, &current) == 0 && current == set);
    memset(&mask, 0xff, sizeof(mask));
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, tid, sizeof(mask), &mask) == 0);
    CHECK(CPU_COUNT(&mask) == 1 && CPU_ISSET(0, &mask));
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_PID, -1, sizeof(mask), &mask) == 0);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, tid, sizeof(mask), &mask) == 0);
    CPU_ZERO(&mask);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_PID, -1, sizeof(mask), &mask) == -1 && errno == EDEADLK);
    CPU_SET(1, &mask);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(mask), &mask) == -1 && errno == EINVAL);
    // ATF's sched_affinity fixture assumes kern.smp.maxcpus > 1. Also
    // cover the single-CPU configuration with an oversized mask.
    cpuset_t wide[2];
    memset(wide, 0, sizeof(wide));
    CPU_SET(0, &wide[0]);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_PID, -1, sizeof(wide), wide) == 0);
    CPU_SET(1, &wide[0]);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_PID, -1, sizeof(wide), wide) == -1 && errno == EINVAL);
    CHECK(sched_setaffinity(0, sizeof(wide), wide) == 0);
    CPU_CLR(1, &wide[0]);
    CPU_SET(0, &wide[1]);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_PID, -1, sizeof(wide), wide) == -1 && errno == EINVAL);
    memset(wide, 0xff, sizeof(wide));
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_PID, -1, sizeof(wide), wide) == 0);
    CHECK(CPU_COUNT(&wide[0]) == 1 && CPU_ISSET(0, &wide[0]) && CPU_COUNT(&wide[1]) == 0);
    CHECK(sched_getcpu() == 0);
    CPU_ZERO(&wide[0]);
    CHECK(sched_setaffinity(0, sizeof(wide), wide) == -1 && errno == EINVAL);
    CHECK(cpuset_getdomain(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(domains), &domains, &policy) == 0);
    CHECK(DOMAINSET_COUNT(&domains) == 1 && DOMAINSET_ISSET(0, &domains));
    CHECK(cpuset_setdomain(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(domains), &domains, 0) == -1 && errno == EINVAL);
    CHECK(cpuset_setdomain(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(domains), &domains, DOMAINSET_POLICY_ROUNDROBIN) == 0);
    CHECK(cpuset_getdomain(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(domains), &domains, &policy) == 0);
    CHECK(policy == DOMAINSET_POLICY_ROUNDROBIN);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(cpuset_getid(CPU_LEVEL_CPUSET, CPU_WHICH_PID, -1, &current) == 0 && current == set);
        CHECK(cpuset_setid(CPU_WHICH_PID, -1, base) == 0);
        CHECK(cpuset_getid(CPU_LEVEL_CPUSET, CPU_WHICH_PID, -1, &current) == 0 && current == base);
        _exit(0);
    }
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(cpuset_getid(CPU_LEVEL_CPUSET, CPU_WHICH_PID, -1, &current) == 0 && current == set);
    CHECK(cpuset_setid(CPU_WHICH_PID, getpid(), base) == 0);
    CHECK(cpuset_setid(CPU_WHICH_PID, -1, set) == -1 && errno == ESRCH);
    puts("affinity probe passed");
    return 0;
}
