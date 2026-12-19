// Run with the stock FreeBSD libc and libthr. Each job is pinned to one CPU.
// A lost syscall, wrong TLS base or stale translation fails the probe.
#include <sys/param.h>
#include <sys/capsicum.h>
#include <sys/cpuset.h>
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { fprintf(stderr, "smp line %d: %s, errno %d\n", __LINE__, #e, errno); return 1; } } while (0)

static _Thread_local unsigned cookie;
static atomic_uint arrived;
static unsigned cpus;
static uint64_t result[4];
static long tids[4];
static volatile uint64_t pages[256][512];

static int
check_cpu(unsigned cpu)
{
    cpuset_t mask, got;
    CPU_ZERO(&mask);
    CPU_SET(cpu, &mask);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(mask), &mask) == 0);
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(got), &got) == 0);
    CHECK(CPU_CMP(&mask, &got) == 0 && sched_getcpu() == (int)cpu);
    CHECK(syscall(SYS_sched_getcpu) == (int)cpu);
    CHECK(thr_self(&tids[cpu]) == 0 && tids[cpu] > 0);
    cookie = 1234 + cpu;
    atomic_fetch_add(&arrived, 1);
    for (unsigned k = 0; atomic_load(&arrived) != cpus; ++k) {
        CHECK(k < 20000);
        sched_yield();
    }
    for (unsigned i = 0; i < nitems(pages); ++i)
        pages[i][cpu] = i + cookie;
    uint64_t value = 7 + cpu;
    for (unsigned i = 0; i < 16; ++i) {
        for (unsigned k = 0; k < 4000000 / cpus; ++k)
            value = value * 6364136223846793005ULL + 1;
        CHECK(sched_getcpu() == (int)cpu && cookie == 1234 + cpu);
    }
    // Force a handoff on every CPU, including the boot CPU, then return
    // to the original affinity. A CPU-local TID cached across jobs fails.
    for (unsigned step = 1; step <= cpus; step++) {
        unsigned target = (cpu + step) % cpus;
        CPU_ZERO(&mask);
        CPU_SET(target, &mask);
        CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(mask), &mask) == 0);
        CHECK(sched_yield() == 0);
        long tid;
        CHECK(thr_self(&tid) == 0 && tid == tids[cpu]);
        CHECK(syscall(SYS_sched_getcpu) == (int)target && cookie == 1234 + cpu);
    }
    result[cpu] = value;
    return 0;
}

static void *
worker(void *arg)
{
    return (void *)(uintptr_t)check_cpu((uintptr_t)arg);
}

// Independently check the entire result in O(log n) using composition of
// affine maps modulo 2^64. A nonzero checksum alone misses lost iterations.
static uint64_t
expected(unsigned cpu)
{
    uint64_t x = 7 + cpu, a = 6364136223846793005ULL, b = 1;
    for (unsigned n = 16 * (4000000 / cpus); n; n >>= 1) {
        if (n & 1)
            x = x * a + b;
        b *= a + 1;
        a *= a;
    }
    return x;
}

// The process outlives its original thread. Join it from a sibling, reuse
// its storage, then exec on the sibling. Keep this out of the timed region.
static pthread_t initial;
static long leader_tid;

static void *
replacement(void *arg)
{
    long tid;
    if (thr_self(&tid) != 0 || tid == *(long *)arg || cookie != 0)
        return NULL;
    cookie = 0xbeef;
    sched_yield();
    long again;
    if (thr_self(&again) != 0 || again != tid || cookie != 0xbeef)
        return NULL;
    return arg;
}

static void *
survivor(void *arg)
{
    long tid, again;
    void *value;
    pid_t pid = getpid();
    if (thr_self(&tid) != 0 || tid == leader_tid || cookie != 0)
        _exit(41);
    cookie = 0xcafe;
    if (pthread_join(initial, &value) != 0 || value != arg)
        _exit(42);
    for (int i = 0; i < 12; i++) {
        pthread_t other;
        if (pthread_create(&other, NULL, replacement, &tid) != 0 ||
            pthread_join(other, &value) != 0 || value != &tid)
            _exit(43);
        if (getpid() != pid || thr_self(&again) != 0 || again != tid ||
            cookie != 0xcafe)
            _exit(44);
    }
    execl("/bin/sh", "sh", "-c", "exit 37", (char *)NULL);
    _exit(45);
}

static int
check_lifetimes(void)
{
    for (int i = 0; i < 4; i++) {
        pid_t child = fork();
        CHECK(child >= 0);
        if (child == 0) {
            pthread_t thread;
            initial = pthread_self();
            if (thr_self(&leader_tid) != 0 ||
                pthread_create(&thread, NULL, survivor, &initial) != 0)
                _exit(40);
            pthread_exit(&initial);
        }
        int status;
        CHECK(waitpid(child, &status, 0) == child);
        if (!WIFEXITED(status) || WEXITSTATUS(status) != 37)
            fprintf(stderr, "smp lifetime child status=%#x\n", status);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 37);
    }
    puts("smp thread lifetimes passed");
    return 0;
}

// Keep CPU 0 runnable throughout the ordinary I/O workload. Counters
// come from the common dispatcher, independent of sched_getcpu and the
// read-only batch path. GENERIC runs the same operations without the OID.
static atomic_uint progress, done;
static uint64_t before[4][640], after[4][640];
static unsigned char source[12288], dest[12288];

static int
pin(unsigned cpu)
{
    cpuset_t mask;
    CPU_ZERO(&mask);
    CPU_SET(cpu, &mask);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(mask), &mask) == 0);
    CHECK(sched_getcpu() == (int)cpu);
    return 0;
}

static void *
busy(void *unused)
{
    (void)unused;
    if (pin(0) != 0) {
        atomic_store(&done, 1);
        return (void *)1;
    }
    while (!atomic_load_explicit(&done, memory_order_relaxed))
        atomic_fetch_add_explicit(&progress, 1, memory_order_relaxed);
    return NULL;
}

static int
check_dispatch(void)
{
    const char *oid = "kern.swiftbsd.smp_dispatch";
    size_t len = sizeof(before);
    int counted = sysctlbyname(oid, before, &len, NULL, 0) == 0;
    CHECK(counted ? len == cpus * sizeof(before[0]) : errno == ENOENT);
    pthread_t load;
    if (cpus > 1) {
        CHECK(pthread_create(&load, NULL, busy, NULL) == 0);
        while (!atomic_load(&progress)) {
            CHECK(!atomic_load(&done));
            CHECK(sched_yield() == 0);
        }
    }
    for (unsigned cpu = 0; cpu < cpus; cpu++) {
        CHECK(pin(cpu) == 0);
        char path[64];
        snprintf(path, sizeof(path), "/tmp/smp-io-%d-%u", getpid(), cpu);
        const size_t size = 8193 + cpu * 257;
        for (unsigned i = 0; i < size; i++)
            source[i] = (unsigned char)(i * 7 + cpu + 1);
        if (counted) {
            len = sizeof(before);
            CHECK(sysctlbyname(oid, before, &len, NULL, 0) == 0);
        }
        unsigned start = atomic_load(&progress);
        int fd = syscall(SYS_openat, AT_FDCWD, path, O_CREAT | O_EXCL | O_RDWR, 0600);
        CHECK(fd >= 0 && unlink(path) == 0);
        CHECK(write(fd, source, size) == (ssize_t)size);
        int other = dup(fd);
        CHECK(other >= 0 && lseek(fd, 0, SEEK_SET) == 0);
        CHECK(read(other, dest, 31) == 31);
        CHECK(syscall(SYS_read, fd, dest + 31, size - 31) == (ssize_t)size - 31);
        CHECK(memcmp(source, dest, size) == 0 && read(other, dest, 1) == 0);
        cap_rights_t rights;
        CHECK(cap_rights_limit(other, cap_rights_init(&rights, CAP_READ)) == 0);
        CHECK(write(other, source, 1) == -1 && errno == ENOTCAPABLE);
        CHECK(close(other) == 0 && close(fd) == 0);
        CHECK(close(fd) == -1 && errno == EBADF);
        if (counted) {
            len = sizeof(after);
            CHECK(sysctlbyname(oid, after, &len, NULL, 0) == 0 && len == cpus * sizeof(after[0]));
            CHECK(after[cpu][SYS_openat] > before[cpu][SYS_openat]);
            CHECK(after[cpu][SYS_read] >= before[cpu][SYS_read] + 3);
            CHECK(after[cpu][SYS_write] >= before[cpu][SYS_write] + 2);
            CHECK(after[cpu][SYS_close] >= before[cpu][SYS_close] + 3);
        }
        if (cpu > 0) {
            // A fast native guest may finish inside one scheduler quantum.
            for (unsigned i = 0; atomic_load(&progress) == start; i++) {
                CHECK(i < 10000 && sched_yield() == 0);
            }
        }
        printf("smp file dispatch cpu=%u counters=%d\n", cpu, counted);
    }
    if (cpus > 1) {
        atomic_store(&done, 1);
        void *status;
        CHECK(pthread_join(load, &status) == 0 && status == NULL);
    }
    puts("smp file dispatch passed");
    return 0;
}

// More than a pipe can buffer. A sleeping writer must resume on its
// original CPU without re-entering the syscall or repeating any prefix.
static unsigned char payload[256 * 1024];

static int
drain(int fd)
{
    CHECK(pin(0) == 0);
    size_t consumed = 0;
    for (;;) {
        ssize_t n = read(fd, dest, sizeof(dest));
        CHECK(n >= 0);
        if (!n) break;
        CHECK((size_t)n <= sizeof(payload) - consumed);
        CHECK(memcmp(payload + consumed, dest, n) == 0);
        consumed += n;
    }
    CHECK(consumed == sizeof(payload));
    return 0;
}

static int
check_pipe(void)
{
    unsigned cpu = cpus - 1;
    CHECK(pin(cpu) == 0);
    for (unsigned i = 0; i < sizeof(payload); i++)
        payload[i] = (unsigned char)(i ^ (i >> 9) ^ (i >> 16));
    int p[2];
    CHECK(pipe(p) == 0);
    pid_t reader = fork();
    CHECK(reader >= 0);
    if (reader == 0) {
        close(p[1]);
        _exit(drain(p[0]));
    }
    CHECK(close(p[0]) == 0);
    const char *oid = "kern.swiftbsd.smp_dispatch";
    size_t len = sizeof(before);
    int counted = sysctlbyname(oid, before, &len, NULL, 0) == 0;
    CHECK(counted ? len == cpus * sizeof(before[0]) : errno == ENOENT);
    CHECK(write(p[1], payload, sizeof(payload)) == (ssize_t)sizeof(payload));
    CHECK(close(p[1]) == 0);
    int status;
    CHECK(waitpid(reader, &status, 0) == reader && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(sched_getcpu() == (int)cpu);
    if (counted) {
        len = sizeof(after);
        CHECK(sysctlbyname(oid, after, &len, NULL, 0) == 0 && len == cpus * sizeof(after[0]));
        CHECK(after[cpu][SYS_write] == before[cpu][SYS_write] + 1);
    }
    printf("smp pipe dispatch cpu=%u counters=%d passed\n", cpu, counted);
    return 0;
}

// Record the cost of ordinary dispatch separately from the compute loop.
// One runnable caller, a warm mutable file, and no work stealing or spinner.
// Include the same open/write/seek/read/close and byte check on each CPU.
static int
time_dispatch(unsigned cpu)
{
    CHECK(pin(cpu) == 0);
    char path[64];
    snprintf(path, sizeof(path), "/tmp/smp-loop-%d-%u", getpid(), cpu);
    int fd = openat(AT_FDCWD, path, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0);
    const size_t size = 8192;
    CHECK(write(fd, source, size) == (ssize_t)size && close(fd) == 0);
    struct timespec start, stop;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    const unsigned rounds = 64;
    for (unsigned i = 0; i < rounds; i++) {
        source[i] ^= 0x5a;
        fd = openat(AT_FDCWD, path, O_RDWR);
        CHECK(fd >= 0 && write(fd, source, size) == (ssize_t)size);
        CHECK(lseek(fd, 0, SEEK_SET) == 0);
        CHECK(read(fd, dest, size) == (ssize_t)size);
        CHECK(close(fd) == 0 && memcmp(source, dest, size) == 0);
    }
    CHECK(clock_gettime(CLOCK_MONOTONIC, &stop) == 0);
    CHECK(unlink(path) == 0 && sched_getcpu() == (int)cpu);
    long long ns = (long long)(stop.tv_sec - start.tv_sec) * 1000000000 +
        stop.tv_nsec - start.tv_nsec;
    CHECK(ns > 0);
    printf("smp file loop cpu=%u rounds=%u mean-ns=%lld\n", cpu, rounds, ns / rounds);
    return 0;
}

// Include wakeup, scheduling and syscall return in both directions.
// One untimed exchange gets fork and affinity setup out of the interval.
static int
time_pipe(void)
{
    const unsigned rounds = 128;
    int req[2], ack[2], status;
    CHECK(pin(0) == 0 && pipe(req) == 0 && pipe(ack) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    alarm(20);
    if (!child) {
        close(req[1]);
        close(ack[0]);
        if (pin(cpus - 1)) _exit(2);
        for (unsigned i = 0; i <= rounds; i++) {
            unsigned char token;
            if (read(req[0], &token, 1) != 1 || token != i ||
                write(ack[1], &token, 1) != 1) _exit(3);
        }
        _exit(0);
    }
    close(req[0]);
    close(ack[1]);
    struct timespec start, stop;
    for (unsigned i = 0; i <= rounds; i++) {
        if (i == 1) CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
        unsigned char token = i, reply;
        CHECK(write(req[1], &token, 1) == 1 && read(ack[0], &reply, 1) == 1 && token == reply);
    }
    CHECK(clock_gettime(CLOCK_MONOTONIC, &stop) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    close(req[1]);
    close(ack[0]);
    alarm(0);
    long long ns = (long long)(stop.tv_sec - start.tv_sec) * 1000000000 +
        stop.tv_nsec - start.tv_nsec;
    CHECK(ns > 0);
    printf("smp pipe roundtrip rounds=%u mean-ns=%lld\n", rounds, ns / rounds);
    return 0;
}

// Exercise the same mutable file handlers on stock FreeBSD and SwiftBSD.
// Each worker owns a different inode, so no data dependency serializes them.
enum { io_size = 49152, io_rounds = 128 };
static unsigned char src[4][io_size], dst[4][io_size];
static struct timespec started[4], ended[4];
static atomic_uint ready;

static int
mutable_worker(unsigned cpu)
{
    char path[64];
    CHECK(pin(cpu) == 0);
    snprintf(path, sizeof(path), "/tmp/smp-io-%d-%u", getpid(), cpu);
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0);
    memset(src[cpu], cpu + 1, io_size);
    memset(dst[cpu], 0, io_size);
    CHECK(write(fd, src[cpu], io_size) == io_size);
    atomic_fetch_add(&ready, 1);
    while (atomic_load(&ready) < cpus) sched_yield();
    CHECK(clock_gettime(CLOCK_MONOTONIC, &started[cpu]) == 0);
    for (unsigned i = 0; i < io_rounds; ++i) {
        size_t offset = i % 31;
        ssize_t n = io_size - offset;
        src[cpu][offset] = i + cpu;
        src[cpu][io_size - 1] = i ^ cpu;
        CHECK(pwrite(fd, src[cpu] + offset, n, offset) == n);
        CHECK(pread(fd, dst[cpu], io_size, 0) == io_size);
        CHECK(memcmp(src[cpu], dst[cpu], io_size) == 0);
    }
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ended[cpu]) == 0);
    CHECK(lseek(fd, 0, SEEK_CUR) == io_size);
    struct stat st;
    CHECK(fstat(fd, &st) == 0 && st.st_size == io_size && S_ISREG(st.st_mode));
    CHECK((fcntl(fd, F_GETFL) & O_ACCMODE) == O_RDWR);
    CHECK(fcntl(fd, F_GETFD) == 0);
    CHECK(syscall(SYS_lseek, fd, (off_t)-1, SEEK_END) == io_size - 1);
    CHECK(read(fd, dst[cpu], 1) == 1 && dst[cpu][0] == src[cpu][io_size - 1]);
    CHECK(close(fd) == 0 && unlink(path) == 0);
    return 0;
}

// A non-divisor of the ring size exercises wraparound in each direction.
// Keep producer and consumer on the same CPU for this throughput test.
// check_pipe() and time_pipe() separately test blocking and cross-CPU wakes.
static atomic_uint pipes_ready;

static int
pipe_worker(unsigned cpu)
{
    int ends[2];
    CHECK(pin(cpu) == 0 && pipe(ends) == 0);
    atomic_fetch_add(&pipes_ready, 1);
    while (atomic_load(&pipes_ready) < cpus) sched_yield();
    CHECK(clock_gettime(CLOCK_MONOTONIC, &started[cpu]) == 0);
    for (unsigned i = 0; i < io_rounds; ++i) {
        const ssize_t n = 3073;
        src[cpu][0] = i;
        src[cpu][n - 1] = cpu ^ i;
        CHECK(write(ends[1], src[cpu], n) == n);
        CHECK(read(ends[0], dst[cpu], n) == n);
        CHECK(memcmp(src[cpu], dst[cpu], n) == 0);
    }
    CHECK(clock_gettime(CLOCK_MONOTONIC, &ended[cpu]) == 0);
    CHECK(close(ends[0]) == 0 && close(ends[1]) == 0);
    return 0;
}

static void *
pipe_thread(void *arg)
{
    return (void *)(uintptr_t)pipe_worker((uintptr_t)arg);
}

static void *
mutable_thread(void *arg)
{
    return (void *)(uintptr_t)mutable_worker((uintptr_t)arg);
}

static int
time_parallel(int pipes)
{
    pthread_t threads[4];
    alarm(30);
    for (uintptr_t i = 1; i < cpus; ++i)
        CHECK(pthread_create(&threads[i], NULL, pipes ? pipe_thread : mutable_thread, (void *)i) == 0);
    CHECK((pipes ? pipe_worker(0) : mutable_worker(0)) == 0);
    long long first = INT64_MAX, last = 0;
    for (unsigned i = 0; i < cpus; ++i) {
        void *status;
        if (i) CHECK(pthread_join(threads[i], &status) == 0 && status == NULL);
        long long begin = (long long)started[i].tv_sec * 1000000000 + started[i].tv_nsec;
        long long end = (long long)ended[i].tv_sec * 1000000000 + ended[i].tv_nsec;
        if (begin < first) first = begin;
        if (end > last) last = end;
    }
    alarm(0);
    CHECK(last > first);
    printf("smp %s workers=%u rounds=%d elapsed-us=%lld\n", pipes ? "rings" : "mutable",
        cpus, io_rounds, (last - first) / 1000);
    return 0;
}

// Every duplicate must consume the same open description offset. A lost
// update, torn record or accidental append through a private cursor fails.
enum { records = 40, record_size = 257 };
static int aliases[4];
static atomic_uint writers;

static int
write_records(unsigned cpu)
{
    CHECK(pin(cpu) == 0);
    unsigned char record[record_size];
    atomic_fetch_add(&writers, 1);
    while (atomic_load(&writers) < cpus) sched_yield();
    for (unsigned i = 0; i < records; ++i) {
        memset(record, cpu * records + i, sizeof(record));
        CHECK(write(aliases[cpu], record, sizeof(record)) == sizeof(record));
    }
    return 0;
}

static void *
record_thread(void *arg)
{
    return (void *)(uintptr_t)write_records((uintptr_t)arg);
}

static int
shared_offset(void)
{
    char path[64];
    snprintf(path, sizeof(path), "/tmp/smp-shared-%d", getpid());
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && unlink(path) == 0);
    unsigned total = records * cpus;
    CHECK(ftruncate(fd, record_size * total) == 0);
    alarm(30);
    pthread_t threads[4];
    for (unsigned i = 0; i < cpus; ++i) CHECK((aliases[i] = dup(fd)) >= 0);
    for (uintptr_t i = 1; i < cpus; ++i)
        CHECK(pthread_create(&threads[i], NULL, record_thread, (void *)i) == 0);
    CHECK(write_records(0) == 0);
    for (unsigned i = 0; i < cpus; ++i) {
        void *status;
        if (i) CHECK(pthread_join(threads[i], &status) == 0 && status == NULL);
        CHECK(close(aliases[i]) == 0);
    }
    CHECK(lseek(fd, 0, SEEK_CUR) == record_size * total);
    CHECK(lseek(fd, 0, SEEK_SET) == 0);
    unsigned char record[record_size], seen[4 * records] = {0};
    for (unsigned i = 0; i < total; ++i) {
        CHECK(read(fd, record, sizeof(record)) == sizeof(record));
        CHECK(record[0] < total && !seen[record[0]]);
        seen[record[0]] = 1;
        for (unsigned j = 1; j < sizeof(record); ++j) CHECK(record[j] == record[0]);
    }
    CHECK(read(fd, record, 1) == 0 && close(fd) == 0);
    alarm(0);
    puts("smp shared offset passed");
    return 0;
}

int
main(void)
{
    size_t len = sizeof(cpus);
    CHECK(sysctlbyname("hw.ncpu", &cpus, &len, NULL, 0) == 0 && cpus >= 1 && cpus <= 4);
    unsigned count = 0;
    CHECK(sysctlbyname("kern.smp.cpus", &count, &len, NULL, 0) == 0 && count == cpus);
    CHECK(sysctlbyname("kern.smp.active", &count, &len, NULL, 0) == 0 && count == (cpus > 1));
    CHECK(sysctlbyname("kern.smp.maxid", &count, &len, NULL, 0) == 0 && count == cpus - 1);
    cpuset_t mask;
    CHECK(cpuset_getaffinity(CPU_LEVEL_WHICH, CPU_WHICH_PID, -1, sizeof(mask), &mask) == 0);
    CHECK(CPU_COUNT(&mask) == (int)cpus);
    CPU_ZERO(&mask);
    CPU_SET(cpus, &mask);
    CHECK(cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(mask), &mask) == -1 && errno == EINVAL);
    printf("smp available=%u\n", cpus);
    CHECK(check_lifetimes() == 0);
    pthread_t threads[4];
    struct timespec start, stop;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    for (uintptr_t i = 1; i < cpus; ++i)
        CHECK(pthread_create(&threads[i], NULL, worker, (void *)i) == 0);
    CHECK(check_cpu(0) == 0);
    for (unsigned i = 1; i < cpus; ++i) {
        void *status;
        CHECK(pthread_join(threads[i], &status) == 0 && status == NULL);
    }
    CHECK(clock_gettime(CLOCK_MONOTONIC, &stop) == 0);
    for (unsigned i = 0; i < cpus; ++i) {
        CHECK(result[i] == expected(i));
        for (unsigned j = 0; j < i; j++) CHECK(tids[i] != tids[j]);
        for (unsigned p = 0; p < nitems(pages); ++p)
            CHECK(pages[p][i] == p + 1234 + i);
    }
    printf("smp elapsed-us=%lld\n", (long long)(stop.tv_sec - start.tv_sec) * 1000000 +
        (stop.tv_nsec - start.tv_nsec) / 1000);
    CHECK(check_dispatch() == 0);
    CHECK(check_pipe() == 0);
    CHECK(time_dispatch(0) == 0);
    if (cpus > 1) CHECK(time_dispatch(cpus - 1) == 0);
    CHECK(time_pipe() == 0);
    puts("smp pipe roundtrip passed");
    CHECK(time_parallel(0) == 0);
    CHECK(time_parallel(1) == 0);
    CHECK(shared_offset() == 0);
    puts("smp probe passed");
    return 0;
}
