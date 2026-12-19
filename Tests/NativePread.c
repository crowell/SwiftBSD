// Run on an installed UFS/ZFS root. On verified UFS, a tiny regular file may
// be read from an SMP job snapshot; writes, mappings and ZFS stay on the BSP.
#include <sys/capsicum.h>
#include <sys/cpuset.h>
#include <sys/mman.h>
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

#define CHECK(test) do { if (!(test)) { \
    fprintf(stderr, "NativePread:%d %s errno=%d\n", __LINE__, #test, errno); \
    _exit(99); \
} } while (0)

static int
fastcalls(uint64_t *counts, int cpus)
{
    size_t size = sizeof(*counts) * cpus;
    return sysctlbyname("kern.swiftbsd.smp_fastcalls", counts, &size, NULL, 0) == 0 &&
        size == sizeof(*counts) * cpus;
}

static void
pin(int cpu)
{
    cpuset_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1,
        sizeof(set), &set) == 0);
}

static uint64_t
microseconds(void)
{
    struct timespec now;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
    return (uint64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

int
main(int argc, char **argv)
{
    CHECK(argc == 1 || (argc == 2 && !strcmp(argv[1], "core")));
    int cpus = 0;
    size_t size = sizeof(cpus);
    CHECK(sysctlbyname("kern.smp.cpus", &cpus, &size, NULL, 0) == 0 &&
        size == sizeof(cpus) && cpus >= 1 && cpus <= 4);
    char name[] = "tiny.XXXXXX";
    int rw = mkstemp(name);
    CHECK(rw >= 0 && pwrite(rw, "A", 1, 0) == 1 && fsync(rw) == 0);
    int ro = open(name, O_RDONLY);
    CHECK(ro >= 0);
    unsigned char *output = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
        MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(output != MAP_FAILED);
    output[0] = 0;
    if (cpus > 1) pin(1);

    uint64_t before[4] = {0}, after[4] = {0};
    int swift = fastcalls(before, cpus);
    uint64_t start = microseconds();
    for (int i = 0; i < 20000; i++) {
        CHECK(pread(ro, output, 1, 0) == 1 && output[0] == 'A');
    }
    printf("native pread one-worker-us=%ju\n", (uintmax_t)(microseconds() - start));
    if (swift) {
        CHECK(fastcalls(after, cpus));
        // The scheduler deliberately avoids AP rendezvous for a lone
        // syscall-heavy process. Record that serial latency separately.
        printf("native pread AP fastcalls=%ju\n",
            (uintmax_t)(after[cpus > 1 ? 1 : 0] - before[cpus > 1 ? 1 : 0]));
    }

    // Separate processes and private output pages must run on every AP.
    // This measures the kernel path rather than moving CPU-meter ticks.
    int ready[2], launch[2];
    CHECK(pipe(ready) == 0 && pipe(launch) == 0);
    pid_t readers[4];
    for (int cpu = 0; cpu < cpus; cpu++) {
        readers[cpu] = fork();
        CHECK(readers[cpu] >= 0);
        if (readers[cpu] == 0) {
            CHECK(close(ready[0]) == 0 && close(launch[1]) == 0);
            pin(cpu);
            int input = open(name, O_RDONLY);
            CHECK(input >= 0);
            unsigned char *target = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
                MAP_ANON | MAP_PRIVATE, -1, 0);
            CHECK(target != MAP_FAILED);
            target[0] = 0;
            CHECK(write(ready[1], "r", 1) == 1);
            unsigned char token;
            CHECK(read(launch[0], &token, 1) == 0);
            for (int i = 0; i < 10000; i++)
                CHECK(pread(input, target, 1, 0) == 1 && target[0] == 'A');
            _exit(0);
        }
    }
    CHECK(close(ready[1]) == 0 && close(launch[0]) == 0);
    unsigned char token;
    for (int cpu = 0; cpu < cpus; cpu++) CHECK(read(ready[0], &token, 1) == 1);
    CHECK(close(ready[0]) == 0);
    if (swift) CHECK(fastcalls(before, cpus));
    start = microseconds();
    CHECK(close(launch[1]) == 0);
    int status;
    for (int cpu = 0; cpu < cpus; cpu++) {
        CHECK(waitpid(readers[cpu], &status, 0) == readers[cpu] &&
            WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    printf("native pread %d-worker-us=%ju\n", cpus,
        (uintmax_t)(microseconds() - start));
    if (swift && cpus > 1) {
        CHECK(fastcalls(after, cpus));
        for (int cpu = 1; cpu < cpus; cpu++) {
            #ifndef ALLOW_SERIAL_BASELINE
            CHECK(after[cpu] - before[cpu] > 1000);
            #endif
            printf("native pread CPU%d fastcalls=%ju\n", cpu,
                (uintmax_t)(after[cpu] - before[cpu]));
        }
    }

    // One-byte writes are atomic for this check. Each read may see the old
    // or new value, but never stale data after the writer has finished.
    int gate[2];
    CHECK(pipe(gate) == 0);
    pid_t writer = fork();
    CHECK(writer >= 0);
    if (writer == 0) {
        if (cpus > 1) pin(0);
        CHECK(close(gate[1]) == 0);
        unsigned char token;
        CHECK(read(gate[0], &token, 1) == 1);
        for (int i = 0; i < 31; i++) {
            CHECK(pwrite(rw, i & 1 ? "A" : "B", 1, 0) == 1);
            usleep(1000);
        }
        CHECK(fsync(rw) == 0);
        _exit(0);
    }
    CHECK(close(gate[0]) == 0 && write(gate[1], "x", 1) == 1 && close(gate[1]) == 0);
    for (int i = 0; i < 20000; i++) {
        CHECK(pread(ro, output, 1, 0) == 1 &&
            (output[0] == 'A' || output[0] == 'B'));
    }
    CHECK(waitpid(writer, &status, 0) == writer && WIFEXITED(status) &&
        WEXITSTATUS(status) == 0);
    CHECK(pread(ro, output, 1, 0) == 1 && output[0] == 'B');

    // A user-writable native mapping changes the bytes without a syscall.
    // Its existence must force native pread back through the BSP.
    unsigned char *mapped = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
        MAP_SHARED, rw, 0);
    CHECK(mapped != MAP_FAILED);
    if (swift) CHECK(fastcalls(before, cpus));
    for (int i = 0; i < 1000; i++) {
        mapped[0] = i & 1 ? 'C' : 'D';
        CHECK(pread(ro, output, 1, 0) == 1 && output[0] == mapped[0]);
    }
    if (swift) {
        CHECK(fastcalls(after, cpus));
        // Global counters can include a few unrelated daemon calls.
        // The mapped file's thousand reads must not use the AP path.
        for (int cpu = 0; cpu < cpus; cpu++)
            CHECK(after[cpu] - before[cpu] < 32);
    }
    CHECK(msync(mapped, 4096, MS_SYNC) == 0 && munmap(mapped, 4096) == 0);

    // A limited descriptor must retain FreeBSD Capsicum's errno.
    pid_t limited = fork();
    CHECK(limited >= 0);
    if (limited == 0) {
        int fd = open(name, O_RDONLY);
        CHECK(fd >= 0);
        cap_rights_t rights;
        CHECK(cap_rights_limit(fd, cap_rights_init(&rights, CAP_READ)) == 0);
        errno = 0;
        CHECK(pread(fd, output, 1, 0) == -1 && errno == ENOTCAPABLE);
        _exit(0);
    }
    CHECK(waitpid(limited, &status, 0) == limited && WIFEXITED(status) &&
        WEXITSTATUS(status) == 0);

    CHECK(pread(ro, NULL, 0, 0) == 0);
    CHECK(pread(ro, (void *)(uintptr_t)1, 1, 4096) == 0);
    errno = 0;
    CHECK(pread(ro, output, 1, -1) == -1 && errno == EINVAL);
    errno = 0;
    CHECK(pread(ro, (void *)(uintptr_t)1, 1, 0) == -1 && errno == EFAULT);
    // Descriptor reuse must never keep the previous job's bytes.
    char different[] = "tiny-other.XXXXXX";
    int other = mkstemp(different);
    CHECK(other >= 0 && pwrite(other, "E", 1, 0) == 1);
    CHECK(dup2(other, ro) == ro);
    CHECK(pread(ro, output, 1, 0) == 1 && output[0] == 'E');
    puts("Native pread core, fd reuse and mapped fallback passed");
    if (argc == 2) {
        CHECK(close(rw) == 0 && close(ro) == 0 && close(other) == 0);
        CHECK(munmap(output, 4096) == 0);
        CHECK(unlink(name) == 0 && unlink(different) == 0);
        puts("Native tiny pread passed");
        return 0;
    }

    // A renamed-away, then unlinked, native inode remains readable through
    // its existing open descriptions on stock FreeBSD. Check SwiftBSD too;
    // the AP must never confuse a recycled registry slot with the old file.
    int old = open(name, O_RDONLY);
    CHECK(old >= 0);
    CHECK(rename(different, name) == 0);
    CHECK(pread(old, output, 1, 0) == 1 && output[0] == 'C');
    int current = open(name, O_RDONLY);
    CHECK(current >= 0 && pread(current, output, 1, 0) == 1 && output[0] == 'E');
    CHECK(unlink(name) == 0);
    CHECK(pread(current, output, 1, 0) == 1 && output[0] == 'E');
    CHECK(close(current) == 0 && close(old) == 0 && close(other) == 0);
    CHECK(close(rw) == 0 && close(ro) == 0 && munmap(output, 4096) == 0);
    puts("Native tiny pread passed");
    return 0;
}
