// FreeBSD LP64 process, thread, descendant and resource-limit accounting.
#include <sys/types.h>
#include <sys/event.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "accounting line %d failed (%s), errno %d\n",    \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static int64_t
cpu_us(const struct rusage *ru)
{
    return (ru->ru_utime.tv_sec + ru->ru_stime.tv_sec) * 1000000LL +
        ru->ru_utime.tv_usec + ru->ru_stime.tv_usec;
}

static void
work(void)
{
    volatile uint32_t n = 1;
    for (int i = 0; i < 2000000; i++)
        n = n * 17 + 5;
}

static int
limits(void)
{
    rlim_t before, during, after;
    CHECK(getrlimitusage(RLIMIT_NOFILE, 0, &before) == 0);
    int fd = dup(STDOUT_FILENO);
    CHECK(fd >= 0);
    CHECK(getrlimitusage(RLIMIT_NOFILE, GETRLIMITUSAGE_EUID, &during) == 0 && during == before + 1);
    CHECK(close(fd) == 0);
    CHECK(getrlimitusage(RLIMIT_NOFILE, 0, &after) == 0 && before == after);
    CHECK(getrlimitusage(RLIMIT_NOFILE, 2, &after) == -1 && errno == EINVAL);
    CHECK(getrlimitusage(RLIMIT_FSIZE, 0, &after) == -1 && errno == ENXIO);
    CHECK(getrlimitusage(RLIM_NLIMITS, 0, &after) == -1 && errno == EINVAL);
    CHECK(getrlimitusage(RLIMIT_CPU, 0, &after) == 0 && after >= 0);
    CHECK(getrlimitusage(RLIMIT_STACK, 0, &after) == 0 && after > 0);
    CHECK(getrlimitusage(RLIMIT_RSS, 0, &after) == 0 && after > 0);
    CHECK(getrlimitusage(RLIMIT_NPROC, 0, &after) == 0 && after > 0);
    CHECK(getrlimitusage(RLIMIT_VMEM, 0, &before) == 0);
    char *mapping = mmap(NULL, 65536, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(mapping != MAP_FAILED);
    memset(mapping, 1, 65536);
    CHECK(getrlimitusage(RLIMIT_VMEM, 0, &during) == 0 && during >= before + 65536);
    CHECK(munmap(mapping, 65536) == 0);
    CHECK(getrlimitusage(RLIMIT_VMEM, 0, &after) == 0 && after <= during - 65536);
    return 0;
}

static void
descendant(int ready)
{
    char token;
    if (read(ready, &token, 1) != 1)
        _exit(2);
    pid_t pid = fork();
    if (pid < 0)
        _exit(3);
    if (pid == 0) {
        work();
        _exit(0);
    }
    int status;
    if (waitpid(pid, &status, 0) != pid || status != 0)
        _exit(4);
    work();
    _exit(0x123);
}

static int
child_usage(void)
{
    struct rusage before, after, reaped;
    struct __wrusage report;
    siginfo_t info;
    int sync[2], status = -1;
    CHECK(pipe(sync) == 0);
    CHECK(getrusage(RUSAGE_CHILDREN, &before) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        close(sync[1]);
        descendant(sync[0]);
    }
    CHECK(close(sync[0]) == 0);
    CHECK(wait6(P_PID, pid, NULL, WNOHANG, NULL, NULL) == -1 && errno == EINVAL);
    memset(&info, 0xff, sizeof(info));
    CHECK(wait6(P_PID, pid, &status, WNOHANG | WEXITED, &report, &info) == 0);
    CHECK(info.si_pid == pid && info.si_signo == SIGCHLD && info.si_code == CLD_EXITED && status == -1);
    CHECK(write(sync[1], "s", 1) == 1 && close(sync[1]) == 0);
    CHECK(wait6(P_PID, pid, &status, WEXITED | WNOWAIT, &report, &info) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0x23);
    CHECK(info.si_signo == SIGCHLD && info.si_pid == pid && info.si_uid == geteuid());
    CHECK(info.si_code == CLD_EXITED && info.si_status == 0x123);
    CHECK(cpu_us(&report.wru_self) > 0 && cpu_us(&report.wru_children) > 0);
    CHECK(getrusage(RUSAGE_CHILDREN, &after) == 0 && cpu_us(&after) == cpu_us(&before));
    CHECK(wait4(pid, &status, 0, &reaped) == pid && WEXITSTATUS(status) == 0x23);
    CHECK(cpu_us(&reaped) > 0);
    CHECK(getrusage(RUSAGE_CHILDREN, &after) == 0 && cpu_us(&after) > cpu_us(&before));
    CHECK(wait6(P_PID, pid, NULL, WNOHANG | WEXITED, NULL, NULL) == -1 && errno == ECHILD);
    return 0;
}

static volatile sig_atomic_t caught;

static void
catch_signal(int signo)
{
    if (signo == SIGUSR1)
        caught++;
}

static int
signal_usage(void)
{
    struct rusage self, thread, children, current;
    sigset_t mask, saved;
    int status;
    CHECK(getrusage(RUSAGE_SELF, &self) == 0);
    CHECK(getrusage(RUSAGE_THREAD, &thread) == 0);
    CHECK(signal(SIGUSR1, SIG_IGN) != SIG_ERR && raise(SIGUSR1) == 0);
    CHECK(sigemptyset(&mask) == 0 && sigaddset(&mask, SIGUSR1) == 0);
    CHECK(sigprocmask(SIG_BLOCK, &mask, &saved) == 0);
    CHECK(signal(SIGUSR1, catch_signal) != SIG_ERR && raise(SIGUSR1) == 0);
    CHECK(caught == 0);
    CHECK(getrusage(RUSAGE_SELF, &current) == 0 && current.ru_nsignals == self.ru_nsignals);
    CHECK(getrusage(RUSAGE_THREAD, &current) == 0 && current.ru_nsignals == thread.ru_nsignals);
    CHECK(sigprocmask(SIG_SETMASK, &saved, NULL) == 0 && caught == 1);
    CHECK(getrusage(RUSAGE_SELF, &current) == 0 && current.ru_nsignals == self.ru_nsignals + 1);
    CHECK(getrusage(RUSAGE_THREAD, &current) == 0 && current.ru_nsignals == thread.ru_nsignals + 1);
    CHECK(getrusage(RUSAGE_CHILDREN, &children) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0)
        _exit(raise(SIGUSR1) == 0 && caught == 2 ? 0 : 1);
    CHECK(wait4(pid, &status, 0, &current) == pid && status == 0 && current.ru_nsignals == 1);
    CHECK(getrusage(RUSAGE_CHILDREN, &current) == 0 && current.ru_nsignals == children.ru_nsignals + 1);
    CHECK(getrusage(RUSAGE_SELF, &current) == 0 && current.ru_nsignals == self.ru_nsignals + 1);
    CHECK(signal(SIGUSR1, SIG_DFL) != SIG_ERR);
    return 0;
}

static int
process_info(void)
{
    struct kinfo_proc kp;
    struct rusage before, after;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    rlim_t size, stack, data, resident;
    CHECK(getrlimitusage(RLIMIT_VMEM, 0, &size) == 0);
    CHECK(getrlimitusage(RLIMIT_DATA, 0, &data) == 0);
    CHECK(getrlimitusage(RLIMIT_STACK, 0, &stack) == 0);
    CHECK(getrlimitusage(RLIMIT_RSS, 0, &resident) == 0);
    size_t n = sizeof(kp);
    CHECK(getrusage(RUSAGE_SELF, &before) == 0);
    CHECK(sysctl(mib, 4, &kp, &n, NULL, 0) == 0 && n == sizeof(kp));
    CHECK(getrusage(RUSAGE_SELF, &after) == 0);
    CHECK(kp.ki_pid == getpid() && kp.ki_start.tv_sec > 0 && kp.ki_runtime > 0);
    CHECK(kp.ki_size == (vm_size_t)size && kp.ki_tsize > 0);
    CHECK(kp.ki_dsize * getpagesize() == data && kp.ki_ssize * getpagesize() == stack);
    CHECK(kp.ki_rssize * getpagesize() >= resident);
    CHECK(cpu_us(&kp.ki_rusage) > 0 && kp.ki_rusage.ru_minflt > 0);
    CHECK(kp.ki_rusage.ru_minflt >= before.ru_minflt && kp.ki_rusage.ru_minflt <= after.ru_minflt);
    CHECK(kp.ki_rusage.ru_maxrss >= before.ru_maxrss && kp.ki_rusage.ru_maxrss <= after.ru_maxrss);
    CHECK(kp.ki_rusage.ru_nsignals == before.ru_nsignals);
    CHECK(cpu_us(&kp.ki_rusage_ch) > 0 && kp.ki_rusage_ch.ru_nsignals == 0);
    CHECK(kp.ki_childtime.tv_sec * 1000000LL + kp.ki_childtime.tv_usec == cpu_us(&kp.ki_rusage_ch));
    mib[2] |= KERN_PROC_INC_THREAD;
    n = sizeof(kp);
    CHECK(sysctl(mib, 4, &kp, &n, NULL, 0) == 0 && n == sizeof(kp));
    CHECK(kp.ki_numthreads == 1 && kp.ki_runtime > 0 && kp.ki_rusage.ru_minflt > 0);
    return 0;
}

static int
job_control(void)
{
    siginfo_t info;
    int status;
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        raise(SIGSTOP);
        for (;;) pause();
    }
    CHECK(wait6(P_PID, pid, &status, WSTOPPED | WNOWAIT, NULL, &info) == pid);
    CHECK(info.si_code == CLD_STOPPED && info.si_status == SIGSTOP);
    CHECK(wait6(P_PGID, getpgrp(), &status, WSTOPPED, NULL, &info) == pid);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    CHECK(kill(pid, SIGCONT) == 0);
    CHECK(wait6(P_UID, geteuid(), &status, WCONTINUED, NULL, &info) == pid);
    CHECK(info.si_code == CLD_CONTINUED && info.si_status == SIGCONT && WIFCONTINUED(status));
    CHECK(kill(pid, SIGKILL) == 0);
    CHECK(wait6(P_ALL, 0, &status, WEXITED, NULL, &info) == pid);
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    CHECK(info.si_code == CLD_KILLED && info.si_status == SIGKILL);
    return 0;
}

int
main(void)
{
    struct rusage before, after;
    CHECK(getrusage(123, &before) == -1 && errno == EINVAL);
    CHECK(getrusage(RUSAGE_THREAD, &before) == 0);
    work();
    CHECK(getrusage(RUSAGE_THREAD, &after) == 0 && cpu_us(&after) > cpu_us(&before));
    CHECK(getrusage(RUSAGE_SELF, &before) == 0);
    work();
    CHECK(getrusage(RUSAGE_SELF, &after) == 0 && cpu_us(&after) > cpu_us(&before));
    CHECK(limits() == 0);
    CHECK(child_usage() == 0);
    CHECK(signal_usage() == 0);
    CHECK(process_info() == 0);
    CHECK(job_control() == 0);
    puts("accounting probe passed");
    return 0;
}
