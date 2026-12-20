// One ELF runs on GENERIC and on the same installed root under SwiftBSD.
// Each worker owns one file and address space. The gate excludes setup.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "native SMP line %d: %s errno=%d\n", __LINE__, #x, errno); \
    _exit(99); \
} } while (0)

#ifndef SMP_SAMPLES
#define SMP_SAMPLES 1
#endif

enum { chunk = 32768, arena = 256 * 1024, rounds = 128, writes = 12 };
static unsigned char data[chunk], buf[chunk];
static int tag;

static uint64_t
now(void)
{
    struct timespec ts;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
    return ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

static int
file(int i, int flags)
{
    char name[32];
    snprintf(name, sizeof(name), "io-%d", i);
    int fd = open(name, flags, 0600);
    CHECK(fd >= 0);
    return fd;
}

static void
pattern(int id, int version)
{
    for (int j = 0; j < chunk; j++)
        data[j] = id * 31 + tag + j / 137 + version;
}

enum phase { protect, map, reads, store, mixed };
static const char *names[] = {"protect", "map", "read", "write", "mixed"};

static void
worker(int id, enum phase phase, int ready, int gate, int report)
{
    cpuset_t set;
    CPU_ZERO(&set);
    CPU_SET(id, &set);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(set), &set) == 0);
    int fd = file(id, O_RDWR);
    pattern(id, phase == mixed ? writes : 0);
    CHECK(pread(fd, buf, chunk, 0) == chunk);
    CHECK(!memcmp(data, buf, chunk));
    if (phase == mixed) phase = id & 1 ? protect : reads;
    unsigned char *p = mmap(NULL, arena, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(p != MAP_FAILED);
    memset(p, id + 1, arena);
    char ch;
    CHECK(write(ready, "r", 1) == 1);
    CHECK(read(gate, &ch, 1) == 0);
    uint64_t start = now();
    for (int i = 0; i < (phase == store ? writes : rounds); i++) {
        if (phase == protect) {
            CHECK(mprotect(p, arena, PROT_READ) == 0);
            CHECK(p[arena - 1] == id + 1);
            CHECK(mprotect(p, arena, PROT_READ | PROT_WRITE) == 0);
            p[0] = i;
        } else if (phase == map) {
            volatile unsigned char *v = mmap(NULL, arena, PROT_READ | PROT_WRITE,
                MAP_PRIVATE | MAP_ANON, -1, 0);
            CHECK(v != MAP_FAILED && !v[0] && !v[arena - 1]);
            v[0] = v[arena - 1] = id + 1;
            CHECK(munmap((void *)v, arena) == 0);
        } else if (phase == reads) {
            CHECK(pread(fd, buf, chunk, 0) == chunk && !memcmp(buf, data, chunk));
        } else {
            pattern(id, i + 1);
            CHECK(pwrite(fd, data, chunk, 0) == chunk);
        }
    }
    if (phase == store) CHECK(fsync(fd) == 0);
    uint64_t interval[] = {start, now()};
    CHECK(sched_getcpu() == id);
    CHECK(write(report, interval, sizeof(interval)) == sizeof(interval));
    CHECK(lseek(fd, 0, SEEK_CUR) == 0);
    CHECK(pread(fd, buf, chunk, 0) == chunk && !memcmp(buf, data, chunk));
    if (phase == store) {
        // Exercise shared description offsets and partial sectors outside
        // the timed region. Leave the bytes unchanged for cold verification.
        int other = dup(fd);
        CHECK(other >= 0 && lseek(fd, 7, SEEK_SET) == 7);
        CHECK(write(other, data + 7, chunk - 17) == chunk - 17);
        CHECK(lseek(fd, 0, SEEK_CUR) == chunk - 10);
        CHECK(lseek(other, 0, SEEK_SET) == 0 && read(fd, buf, chunk) == chunk);
        CHECK(lseek(other, 0, SEEK_CUR) == chunk && !memcmp(buf, data, chunk));
        CHECK(write(fd, data, 512) == 512);
        struct stat st;
        CHECK(fstat(other, &st) == 0 && st.st_size == chunk + 512);
        CHECK(pread(other, buf, 512, chunk) == 512 && !memcmp(data, buf, 512));
        CHECK(ftruncate(fd, chunk) == 0 && fsync(fd) == 0 && close(other) == 0);
        int appender = file(id, O_WRONLY | O_APPEND);
        CHECK(write(appender, data, 1) == 1 && lseek(appender, 0, SEEK_CUR) == chunk + 1);
        CHECK(pwrite(appender, data + 1, 1, 0) == 1);
        CHECK(lseek(appender, 0, SEEK_CUR) == chunk + 1 && close(appender) == 0);
        CHECK(pread(fd, buf, 2, chunk) == 2 && !memcmp(data, buf, 2));
        CHECK(ftruncate(fd, chunk) == 0 && fdatasync(fd) == 0);
    }
    // A forked read-only alias must not become writable through an
    // independent promotion in the child.
    if (phase == map) {
        CHECK(mprotect(p, arena, PROT_READ) == 0);
        pid_t child = fork();
        CHECK(child >= 0);
        if (child == 0) {
            CHECK(mprotect(p, arena, PROT_READ | PROT_WRITE) == 0);
            p[0] = 99;
            _exit(p[0] == 99 ? 0 : 1);
        }
        int status;
        CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status));
        CHECK(*(volatile unsigned char *)p == id + 1);
    }
    CHECK(munmap(p, arena) == 0 && close(fd) == 0);
    _exit(0);
}

static void
run(int n, enum phase phase)
{
    int ready[2], gate[2], reports[2];
    pid_t children[4];
    CHECK(pipe(ready) == 0 && pipe(gate) == 0 && pipe(reports) == 0);
    for (int i = 0; i < n; i++) {
        children[i] = fork();
        CHECK(children[i] >= 0);
        if (!children[i]) {
            CHECK(close(ready[0]) == 0 && close(gate[1]) == 0 && close(reports[0]) == 0);
            worker(i, phase, ready[1], gate[0], reports[1]);
        }
    }
    CHECK(close(ready[1]) == 0 && close(gate[0]) == 0 && close(reports[1]) == 0);
    char ch;
    for (int i = 0; i < n; i++) CHECK(read(ready[0], &ch, 1) == 1);
    CHECK(close(ready[0]) == 0 && close(gate[1]) == 0);
    uint64_t start = UINT64_MAX, end = 0;
    for (int i = 0; i < n; i++) {
        int status;
        CHECK(waitpid(children[i], &status, 0) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
        uint64_t t[2];
        CHECK(read(reports[0], t, sizeof(t)) == sizeof(t) && t[1] > t[0]);
        if (t[0] < start) start = t[0];
        if (t[1] > end) end = t[1];
    }
    CHECK(close(reports[0]) == 0);
    printf("native-smp %s workers=%d us=%ju\n", names[phase], n, (uintmax_t)((end - start) / 1000));
    fflush(stdout);
}

// Exercise partially overlapping and adjacent intervals after timing. The
// write returns before the source is reused. A different description must
// observe the new data, even before fsync or a scheduler handoff.
static void
write_checks(void)
{
    int fd = file(0, O_RDWR), alias = file(0, O_RDWR);
    unsigned char expected[chunk];
    pattern(0, writes);
    memcpy(expected, data, chunk);
    CHECK(pwrite(fd, data, chunk, 0) == chunk);
    memset(buf, 0x34, 4096);
    CHECK(pwrite(fd, buf, 4096, 0) == 4096);
    memcpy(expected, buf, 4096);
    memset(buf, 0x56, 4096);
    CHECK(pwrite(fd, buf, 4096, 2048) == 4096);
    memcpy(expected + 2048, buf, 4096);
    memset(buf, 0x78, 4096);
    CHECK(pwrite(fd, buf, 4096, 6144) == 4096);
    memcpy(expected + 6144, buf, 4096);
    memset(buf, 0, chunk);
    CHECK(pread(alias, buf, chunk, 0) == chunk && !memcmp(expected, buf, chunk));
    // Grow backwards, leave a hole between writes, then fault the source.
    // Bytes in the gap must survive and the failed copy must not publish.
    CHECK(pwrite(fd, data, 4096, 12288) == 4096);
    memcpy(expected + 12288, data, 4096);
    CHECK(pwrite(fd, data, 4096, 8192) == 4096);
    memcpy(expected + 8192, data, 4096);
    CHECK(pwrite(fd, data, 4096, 24576) == 4096);
    memcpy(expected + 24576, data, 4096);
    errno = 0;
    CHECK(pwrite(fd, (void *)(uintptr_t)1, 4096, 24576) == -1 && errno == EFAULT);
    CHECK(pread(alias, buf, chunk, 0) == chunk && !memcmp(expected, buf, chunk));
    CHECK(pwrite(fd, data, chunk, 0) == chunk);
    CHECK(pwrite(fd, expected, chunk, 0) == chunk);
    CHECK(pwrite(fd, data, 512, 16384) == 512);
    memcpy(expected + 16384, data, 512);
    CHECK(fdatasync(alias) == 0);
    CHECK(pread(fd, buf, chunk, 0) == chunk && !memcmp(expected, buf, chunk));
    CHECK(pwrite(fd, expected, chunk, 0) == chunk);
    CHECK(pwrite(fd, data, chunk, 0) == chunk);
    CHECK(close(fd) == 0);
    CHECK(pread(alias, buf, chunk, 0) == chunk && !memcmp(data, buf, chunk));
    CHECK(close(alias) == 0);
#ifndef ALLOW_SERIAL_BASELINE
    const int modes[] = {O_SYNC, O_DSYNC};
    for (int i = 0; i < 2; i++) {
        fd = file(0, O_RDWR | modes[i]);
        int flags = fcntl(fd, F_GETFL);
        CHECK(flags >= 0 && (flags & modes[i]) != 0);
        CHECK(pwrite(fd, expected, chunk, 0) == chunk);
        if (modes[i] == O_SYNC) {
            int other = dup(fd);
            CHECK(other >= 0 && fcntl(other, F_SETFL, flags & ~O_SYNC) == 0);
            CHECK(fcntl(fd, F_GETFL) == (flags & ~O_SYNC));
            CHECK(pwrite(fd, data, chunk, 0) == chunk);
            CHECK(fcntl(other, F_SETFL, flags) == 0);
            CHECK(fcntl(fd, F_GETFL) == flags && close(other) == 0);
        }
        CHECK(pwrite(fd, data, chunk, 0) == chunk);
        CHECK(close(fd) == 0);
    }
#endif
    puts("Native write visibility passed");
}

// Keep these comparisons separate from the 32 KiB hot overwrite loop.
// Both move 384 KiB. The first uses adjacent 4 KiB writes and one final
// fsync. The second requires a durability barrier after each 32 KiB write.
static void
write_timings(void)
{
    int fd = file(0, O_RDWR);
    for (int mode = 0; mode < 2; mode++) {
        int step = mode == 0 ? 4096 : chunk;
        for (int sample = 0; sample < SMP_SAMPLES; sample++) {
            uint64_t start = now();
            for (int i = 1; i <= writes; i++) {
                pattern(0, i);
                for (int pos = 0; pos < chunk; pos += step)
                    CHECK(pwrite(fd, data + pos, step, pos) == step);
                if (mode || i == writes) CHECK(fsync(fd) == 0);
            }
            uint64_t end = now();
            CHECK(pread(fd, buf, chunk, 0) == chunk && !memcmp(buf, data, chunk));
            printf("native-write %s us=%ju\n", mode ? "sync" : "adjacent",
                (uintmax_t)((end - start) / 1000));
        }
    }
    CHECK(close(fd) == 0);
}

int
main(int argc, char **argv)
{
    int cpus;
    size_t len = sizeof(cpus);
    CHECK(sysctlbyname("hw.ncpu", &cpus, &len, NULL, 0) == 0);
    CHECK(cpus == 1 || cpus == 4);
    int verify = argc == 2 && !strcmp(argv[1], "verify");
    tag = argc == 2 ? 73 : 0;
    alarm(100);
    for (int sample = 0; sample < (verify ? 1 : SMP_SAMPLES); sample++) {
        for (int n = 1; n <= cpus; n *= 2) {
            if (verify && n != cpus) continue;
            for (int i = 0; i < n; i++) {
                int fd = file(i, verify ? O_RDONLY : (O_CREAT | O_RDWR));
                pattern(i, verify ? writes : 0);
                if (!verify) CHECK(pwrite(fd, data, chunk, 0) == chunk && fsync(fd) == 0);
                CHECK(pread(fd, buf, chunk, 0) == chunk && !memcmp(data, buf, chunk));
                CHECK(close(fd) == 0);
            }
            if (!verify)
                for (enum phase phase = protect; phase <= mixed; phase++) run(n, phase);
        }
    }
#ifndef ALLOW_SERIAL_BASELINE
    if (!verify && argc == 2 && cpus > 1) {
        unsigned overlap = 0;
        len = sizeof(overlap);
        CHECK(sysctlbyname("kern.swiftbsd.smp_overlap", &overlap, &len, NULL, 0) == 0);
        printf("native-smp overlap=%u\n", overlap);
        unsigned required = 1 | 8 | 16;  // VM, VM with I/O, two file reads
        if (!strcmp(argv[1], "swift-ufs")) required |= 4;  // concurrent write heads
        else required |= 2;  // ZIL appends are ordered, reads can overlap
        CHECK(len == sizeof(overlap) && (overlap & required) == required);
    }
#endif
    if (!verify) {
        write_checks();
        write_timings();
    }
    puts("Native SMP passed");
    return 0;
}
