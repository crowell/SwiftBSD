// Hold a full process table concurrently. All children must receive their
// own alarm, including the highest bit of the kernel's pending timer mask.
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/umtx.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <errno.h>
#include <semaphore.h>
#include <time.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(expr) do {                                                \
    if (!(expr)) {                                                      \
        fprintf(stderr, "processes line %d failed (%s), errno %d\n",    \
            __LINE__, #expr, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static int
child(int gate, pid_t parent)
{
    char byte;
    int signo;
    sigset_t blocked;
    struct itimerval alarm = { .it_value.tv_usec = 20000 };
    CHECK(getppid() == parent);
    sigemptyset(&blocked);
    sigaddset(&blocked, SIGALRM);
    CHECK(sigprocmask(SIG_BLOCK, &blocked, NULL) == 0);
    CHECK(read(gate, &byte, 1) == 0);
    CHECK(setitimer(ITIMER_REAL, &alarm, NULL) == 0);
    CHECK(sigwait(&blocked, &signo) == 0 && signo == SIGALRM);
    return 0;
}

static int
roundtrip(int stock)
{
    int gate[2], n = 0, status;
    pid_t children[64], parent = getpid();
    CHECK(pipe(gate) == 0);
    while (n < (stock ? 60 : 64)) {
        pid_t pid = fork();
        if (pid < 0) {
            CHECK(!stock && errno == EAGAIN);
            break;
        }
        if (pid == 0) {
            close(gate[1]);
            _exit(child(gate[0], parent));
        }
        CHECK(pid != parent);
        for (int i = 0; i < n; i++) CHECK(children[i] != pid);
        children[n++] = pid;
    }
    CHECK(n >= 48 && (stock || children[n - 1] == 64));
    for (int i = 0; i < n; i++) {
        struct kinfo_proc row;
        size_t size = sizeof(row);
        int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, children[i] };
        CHECK(kill(children[i], 0) == 0);
        CHECK(sysctl(mib, 4, &row, &size, NULL, 0) == 0 && size == sizeof(row));
        CHECK(row.ki_pid == children[i] && row.ki_ppid == parent);
    }
    close(gate[0]);
    close(gate[1]);
    for (int i = n - 1; i >= 0; i--) {
        CHECK(waitpid(children[i], &status, 0) == children[i]);
        CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    }
    printf("simultaneous children %d, last PID %d\n", n, children[n - 1]);
    return 0;
}

// Verify a shared semaphore wakes through a different mapping, after
// the inode has lost both its pathname and last open description.
static int
shared_sem(off_t offset)
{
    char name[] = "/tmp/sem-alias.XXXXXX";
    size_t len = 2 * sizeof(sem_t);
    int fd = mkstemp(name), status;
    CHECK(fd >= 0 && unlink(name) == 0 && ftruncate(fd, offset + len) == 0);
    int prot = PROT_READ | PROT_WRITE, flags = MAP_SHARED | MAP_NOSYNC;
    sem_t *a = mmap(NULL, len, prot, flags, fd, offset);
    sem_t *b = mmap(NULL, len, prot, flags, fd, offset);
    CHECK(a != MAP_FAILED && b != MAP_FAILED && a != b && close(fd) == 0);
    CHECK(sem_init(a, 1, 0) == 0 && sem_init(a + 1, 1, 0) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        struct timespec end;
        if (munmap(a, len) != 0 || clock_gettime(CLOCK_REALTIME, &end) != 0)
            _exit(1);
        end.tv_sec += 4;
        _exit(sem_timedwait(b + 1, &end) == 0 ? 0 : 2);
    }
    CHECK(munmap(b, len) == 0);
    for (int i = 0; i < 500 && !(a[1]._kern._count & USEM_HAS_WAITERS); i++)
        usleep(1000);
    CHECK(a[1]._kern._count & USEM_HAS_WAITERS);
    CHECK(sem_post(a) == 0 && sem_post(a + 1) == 0);
    // Posting the last waiter clears this bit before returning. A missed
    // wake could otherwise go unnoticed when libc retries on timeout.
    CHECK(!(a[1]._kern._count & USEM_HAS_WAITERS));
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(sem_trywait(a) == 0 && sem_trywait(a + 1) == -1 && errno == EAGAIN);
    CHECK(sem_destroy(a) == 0 && sem_destroy(a + 1) == 0 && munmap(a, len) == 0);
    return 0;
}

int
main(void)
{
    int stock = getenv("STOCK_FREEBSD_TEST") != NULL;
    if (!stock) {
        struct rlimit limit;
        CHECK(getrlimit(RLIMIT_NPROC, &limit) == 0);
        CHECK(limit.rlim_cur == 64 && limit.rlim_max == 64);
        const char *keys[] = { "kern.maxproc", "kern.maxprocperuid", "kern.pid_max" };
        for (int i = 0; i < 3; i++) {
            int value;
            size_t size = sizeof(value);
            CHECK(sysctlbyname(keys[i], &value, &size, NULL, 0) == 0);
            CHECK(size == sizeof(value) && value == 64);
        }
    }
    CHECK(roundtrip(stock) == 0);
    CHECK(roundtrip(stock) == 0);
    CHECK(shared_sem(0) == 0);
    // A nonzero offset beyond the inline slot forces cache-backed tmpfs.
    CHECK(shared_sem(128 * 1024) == 0);
    puts("processes probe passed");
    return 0;
}
