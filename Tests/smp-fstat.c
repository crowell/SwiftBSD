// Compare FreeBSD fstat(2) bytes and concurrent worker execution on both kernels.
#include <sys/capsicum.h>
#include <sys/cpuset.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "fstat probe line %d: %s (errno=%d)\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

enum { MAX_CPUS = 4, LOOPS = 20000 };
struct interval { int cpu; uint64_t begin, end; };

static uint64_t
microseconds(void)
{
    struct timespec ts;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return (uint64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
}

static void
pin(int cpu)
{
    cpuset_t mask, actual;
    CPU_ZERO(&mask);
    CPU_SET(cpu, &mask);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1,
        sizeof(mask), &mask) == 0);
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1,
        sizeof(actual), &actual) == 0 && CPU_CMP(&mask, &actual) == 0);
}

static int
fastcalls(uint64_t out[MAX_CPUS], int cpus)
{
    size_t size = sizeof(uint64_t) * MAX_CPUS;
    if (sysctlbyname("kern.swiftbsd.smp_fastcalls", out, &size, NULL, 0) < 0) {
        CHECK(errno == ENOENT);
        return 0;
    }
    CHECK(size == sizeof(uint64_t) * (size_t)cpus);
    return 1;
}

static void
edge_cases(const char *path)
{
    int fd = open(path, O_RDONLY);
    CHECK(fd >= 0);
    struct stat expected, actual;
    CHECK(sizeof(expected) == 224);
    CHECK(fstat(fd, &expected) == 0 && S_ISREG(expected.st_mode));
    CHECK(syscall(SYS_fstat, fd, &actual) == 0 &&
        memcmp(&expected, &actual, sizeof(actual)) == 0);
    errno = 0;
    CHECK(fstat(fd, (struct stat *)(uintptr_t)1) == -1 && errno == EFAULT);
    char *cross = mmap(NULL, 8192, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(cross != MAP_FAILED);
    memset(cross, 0, 8192);
    struct stat *spanning = (struct stat *)(cross + 4096 - 64);
    CHECK(fstat(fd, spanning) == 0 &&
        memcmp(spanning, &expected, sizeof(expected)) == 0);
    CHECK(munmap(cross, 8192) == 0);

    // A successful fstat may have nominated fd. Rights reduction and fd
    // replacement must invalidate that hint before any future AP submission.
    pid_t rights = fork();
    CHECK(rights >= 0);
    if (rights == 0) {
        cap_rights_t cap;
        CHECK(cap_rights_limit(fd, cap_rights_init(&cap, CAP_FSTAT, CAP_READ)) == 0);
        CHECK(fstat(fd, &actual) == 0);
        CHECK(cap_rights_limit(fd, cap_rights_init(&cap, CAP_READ)) == 0);
        errno = 0;
        CHECK(fstat(fd, &actual) == -1 && errno == ENOTCAPABLE);
        int other = open(path, O_RDONLY);
        CHECK(other >= 0);
        CHECK(cap_rights_limit(other, cap_rights_init(&cap, CAP_FSTAT)) == 0);
        CHECK(fstat(other, &actual) == 0 && actual.st_ino == expected.st_ino);
        _exit(0);
    }
    int status;
    CHECK(waitpid(rights, &status, 0) == rights &&
        WIFEXITED(status) && WEXITSTATUS(status) == 0);

    char name[] = "/tmp/smpfstat.XXXXXX";
    int replacement = mkstemp(name);
    CHECK(replacement >= 0 && unlink(name) == 0);
    CHECK(write(replacement, "new", 3) == 3);
    CHECK(dup2(replacement, fd) == fd);
    CHECK(fstat(fd, &actual) == 0 && actual.st_size == 3 &&
        actual.st_ino != expected.st_ino);
    CHECK(close(replacement) == 0 && close(fd) == 0);

    int special = open("/dev/null", O_RDONLY);
    CHECK(special >= 0 && fstat(special, &actual) == 0 && S_ISCHR(actual.st_mode));
    CHECK(close(special) == 0);

    pid_t exec_child = fork();
    CHECK(exec_child >= 0);
    if (exec_child == 0) {
        fd = open(path, O_RDONLY);
        CHECK(fd >= 0 && fstat(fd, &actual) == 0);
        char scratch[] = "/tmp/smpfexec.XXXXXX";
        replacement = mkstemp(scratch);
        CHECK(replacement >= 0 && unlink(scratch) == 0);
        CHECK(write(replacement, "new", 3) == 3 && dup2(replacement, fd) == fd);
        CHECK(close(replacement) == 0);
        char number[24];
        CHECK(snprintf(number, sizeof(number), "%d", fd) > 0);
        execl(path, path, "--exec-check", number, (char *)NULL);
        _exit(99);
    }
    CHECK(waitpid(exec_child, &status, 0) == exec_child &&
        WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("fstat edges: exact ABI/EFAULT/Capsicum/fd reuse/exec verified");
}

static void
mutable_metadata(void)
{
    // An installed UFS root uses /root. The package-image guest falls back
    // to /tmp if its base root is read-only. Run the same parity assertions
    // on either backing store, including changes between snapshots.
    char root_name[] = "/root/smpfstat.XXXXXX";
    char temp_name[] = "/tmp/smpfstat.XXXXXX";
    int fd = mkstemp(root_name);
    int root = fd >= 0;
    if (!root)
        fd = mkstemp(temp_name);
    CHECK(fd >= 0);
    struct stat initial, changed, direct;
    CHECK(fstat(fd, &initial) == 0 && S_ISREG(initial.st_mode));
    CHECK(fchmod(fd, 0640) == 0);
    CHECK(ftruncate(fd, 8193) == 0);
    CHECK(fstat(fd, &changed) == 0 && changed.st_size == 8193 &&
        (changed.st_mode & 0777) == 0640 &&
        (initial.st_size != changed.st_size || initial.st_mode != changed.st_mode));
    CHECK(syscall(SYS_fstat, fd, &direct) == 0 &&
        memcmp(&direct, &changed, sizeof(direct)) == 0);
    CHECK(ftruncate(fd, 1) == 0);
    CHECK(fstat(fd, &changed) == 0 && changed.st_size == 1);
    CHECK(syscall(SYS_fstat, fd, &direct) == 0 &&
        memcmp(&direct, &changed, sizeof(direct)) == 0);
    CHECK(close(fd) == 0);
    CHECK(unlink(root ? root_name : temp_name) == 0);
    printf("fstat mutable metadata path=%s verified\n", root ? "/root" : "/tmp");
}

static void
child(int cpu, int indirect, int gate, int ready, int report,
    const char *path, char *cow)
{
    pin(cpu);
    int fd = open(path, O_RDONLY);
    CHECK(fd >= 0);
    struct stat expected;
    CHECK(fstat(fd, &expected) == 0 && S_ISREG(expected.st_mode));
    // The inherited page is COW. Its first fstat must return to the BSP to
    // split it; later AP copies into an independent, resident private page.
    CHECK(cow[0] == 0x5a);
    CHECK(fstat(fd, (struct stat *)cow) == 0 &&
        memcmp(cow, &expected, sizeof(expected)) == 0);
    struct stat *output = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(output != MAP_FAILED);
    memset(output, 0, 4096);
    CHECK(fstat(fd, output) == 0 &&
        memcmp(output, &expected, sizeof(expected)) == 0);
    CHECK(write(ready, "r", 1) == 1);
    char token;
    CHECK(read(gate, &token, 1) == 0);
    struct interval result = {.cpu = cpu, .begin = microseconds()};
    for (int i = 0; i < LOOPS; i++) {
        int rc = indirect ? (int)syscall(SYS_fstat, fd, output) : fstat(fd, output);
        CHECK(rc == 0 && memcmp(output, &expected, sizeof(expected)) == 0);
    }
    result.end = microseconds();
    CHECK(result.end > result.begin);
    CHECK(write(report, &result, sizeof(result)) == sizeof(result));
    CHECK(close(fd) == 0 && munmap(output, 4096) == 0);
    _exit(cpu + 1);
}

static void
run(int cpus, int indirect, const char *path)
{
    int gate[2], ready[2], report[2], status;
    pid_t children[MAX_CPUS];
    uint64_t before[MAX_CPUS] = {0}, after[MAX_CPUS] = {0};
    char *cow = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(cow != MAP_FAILED);
    memset(cow, 0x5a, 4096);
    CHECK(pipe(gate) == 0 && pipe(ready) == 0 && pipe(report) == 0);
    for (int cpu = 0; cpu < cpus; cpu++) {
        children[cpu] = fork();
        CHECK(children[cpu] >= 0);
        if (children[cpu] == 0) {
            CHECK(close(gate[1]) == 0 && close(ready[0]) == 0 && close(report[0]) == 0);
            child(cpu, indirect, gate[0], ready[1], report[1], path, cow);
        }
    }
    CHECK(close(gate[0]) == 0 && close(ready[1]) == 0 && close(report[1]) == 0);
    char token;
    for (int cpu = 0; cpu < cpus; cpu++) CHECK(read(ready[0], &token, 1) == 1);
    int has_fast = fastcalls(before, cpus);
    CHECK(close(gate[1]) == 0 && close(ready[0]) == 0);
    uint64_t first = UINT64_MAX, last = 0, overlap_first = 0, overlap_last = UINT64_MAX;
    for (int cpu = 0; cpu < cpus; cpu++) {
        struct interval interval;
        CHECK(read(report[0], &interval, sizeof(interval)) == sizeof(interval));
        CHECK(interval.cpu >= 0 && interval.cpu < cpus && interval.end > interval.begin);
        if (interval.begin < first) first = interval.begin;
        if (interval.end > last) last = interval.end;
        if (interval.begin > overlap_first) overlap_first = interval.begin;
        if (interval.end < overlap_last) overlap_last = interval.end;
    }
    CHECK(close(report[0]) == 0);
    for (int cpu = 0; cpu < cpus; cpu++) {
        CHECK(waitpid(children[cpu], &status, 0) == children[cpu]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == cpu + 1);
    }
    for (int i = 0; i < 4096; i++) CHECK(cow[i] == 0x5a);
    CHECK(munmap(cow, 4096) == 0);
    CHECK(cpus == 1 || overlap_last > overlap_first);
    printf("fstat mode=%s workers=%d calls=%d wall-us=%ju overlap-us=%ju\n",
        indirect ? "indirect" : "direct", cpus, LOOPS * cpus,
        (uintmax_t)(last - first),
        (uintmax_t)(overlap_last > overlap_first ? overlap_last - overlap_first : 0));
    if (has_fast) {
        CHECK(fastcalls(after, cpus));
        printf("fastcalls");
        for (int cpu = 0; cpu < cpus; cpu++) {
            CHECK(after[cpu] >= before[cpu]);
            printf(" %ju", (uintmax_t)(after[cpu] - before[cpu]));
        }
        putchar('\n');
    }
    fflush(stdout);
}

int
main(int argc, char **argv)
{
    if (argc == 3 && strcmp(argv[1], "--exec-check") == 0) {
        struct stat value;
        CHECK(fstat(atoi(argv[2]), &value) == 0 && value.st_size == 3);
        return 0;
    }
    CHECK(argc == 1);
    int cpus = 0;
    size_t size = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &size, NULL, 0) == 0 &&
        size == sizeof(cpus) && cpus >= 1 && cpus <= MAX_CPUS);
    printf("fstat SMP cpus=%d\n", cpus);
    edge_cases(argv[0]);
    mutable_metadata();
    run(cpus, 0, argv[0]);
    run(cpus, 1, argv[0]);
    puts("fstat SMP probe passed");
    return 0;
}
