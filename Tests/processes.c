// Hold a full process table concurrently. All children must receive their
// own alarm, including the highest bit of the kernel's pending timer mask.
#include <sys/types.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <errno.h>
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
    puts("processes probe passed");
    return 0;
}
