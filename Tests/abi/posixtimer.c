// Exercise FreeBSD's raw timer IDs. librt wraps them in pointer handles.
#include <sys/types.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do {                                               \
    errno = 0;                                                         \
    if (!(expr)) {                                                     \
        fprintf(stderr, "posixtimer line %d failed (%s), errno %d\n",  \
            __LINE__, #expr, errno);                                   \
        return 1;                                                      \
    }                                                                  \
} while (0)

static volatile sig_atomic_t caught, source, payload;

static void
capture(int signo, siginfo_t *info, void *context)
{
    (void)context;
    if ((signo == SIGALRM || signo == SIGCONT) && info->si_code == SI_TIMER) {
        source = info->si_timerid;
        payload = info->si_value.sival_int;
        caught = 1;
    }
}

// A SIGEV_THREAD_ID notification can have process-wide job-control
// effects even if its handler is ignored or its target is stopped.
static int
stopped_timer(int signo, int catch_cont)
{
    int status;
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        struct sigaction sa = { .sa_sigaction = capture, .sa_flags = SA_SIGINFO };
        struct sigevent event = { .sigev_notify = SIGEV_THREAD_ID, .sigev_signo = signo };
        struct itimerspec spec = {{0, 0}, {0, 250000000}};
        long tid;
        int id;
        caught = 0;
        sigemptyset(&sa.sa_mask);
        if (catch_cont && sigaction(SIGCONT, &sa, NULL) != 0)
            _exit(2);
        if (thr_self(&tid) != 0)
            _exit(3);
        event.sigev_notify_thread_id = tid;
        event.sigev_value.sival_int = 123;
        if (syscall(SYS_ktimer_create, CLOCK_MONOTONIC, &event, &id) != 0 ||
            syscall(SYS_ktimer_settime, id, 0, &spec, NULL) != 0 ||
            kill(getpid(), SIGSTOP) != 0)
            _exit(4);
        if (catch_cont && (!caught || source != id || payload != 123))
            _exit(5);
        _exit(0);
    }
    CHECK(waitpid(child, &status, WUNTRACED) == child);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    for (int i = 0; i < 200; ++i) {
        pid_t pid = waitpid(child, &status, WNOHANG);
        if (pid == child) {
            if (signo == SIGKILL)
                CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
            else
                CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
            return 0;
        }
        if (pid == -1 && errno != EINTR)
            return 1;
        (void)usleep(10000);
    }
    // Keep a broken timer from leaving the test child stopped forever.
    (void)kill(child, SIGKILL);
    (void)waitpid(child, NULL, 0);
    return 1;
}

int
main(void)
{
    clockid_t pc, tc;
    long tid;
    CHECK(thr_self(&tid) == 0);
    struct timespec before, after, wait = {2, 0};
    CHECK(clock_getcpuclockid(0, &pc) == 0);
    CHECK(clock_getcpuclockid2(0, CPUCLOCK_WHICH_TID, &tc) == 0);
    CHECK((unsigned)pc == (0xc0000000u | getpid()));
    CHECK((unsigned)tc == (0x80000000u | tid));
    CHECK(clock_getres(tc, &after) == 0 && after.tv_nsec > 0);
    CHECK(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &before) == 0);
    for (volatile int n = 0; n < 3000000; n++) {}
    CHECK(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &after) == 0);
    CHECK(timespeccmp(&after, &before, >));
    CHECK(clock_gettime(pc, &after) == 0 && clock_gettime(tc, &after) == 0);
    CHECK(clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &after) == 0);
    CHECK(clock_getcpuclockid2(0, 7, &pc) == -1 && errno == EINVAL);

    struct sigevent event = { .sigev_notify = SIGEV_NONE };
    struct itimerspec spec = {{0, 0}, {5, 0}}, out;
    int id, status;
    CHECK(syscall(SYS_ktimer_create, CLOCK_THREAD_CPUTIME_ID, &event, &id) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_ktimer_create, CLOCK_REALTIME, &event, &id) == 0 && id >= 3);
    CHECK(syscall(SYS_ktimer_settime, id, 0, &spec, &out) == 0);
    CHECK(out.it_value.tv_sec == 0 && out.it_value.tv_nsec == 0);
    CHECK(syscall(SYS_ktimer_gettime, id, &out) == 0 && out.it_value.tv_sec > 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0)
        _exit(syscall(SYS_ktimer_gettime, id, &out) == -1 && errno == EINVAL ? 0 : 1);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    spec.it_value.tv_nsec = 1000000000;
    CHECK(syscall(SYS_ktimer_settime, id, 0, &spec, NULL) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_ktimer_delete, id) == 0);
    CHECK(syscall(SYS_ktimer_delete, id) == -1 && errno == EINVAL);

    sigset_t mask;
    siginfo_t info;
    sigemptyset(&mask);
    sigaddset(&mask, SIGUSR1);
    CHECK(sigprocmask(SIG_BLOCK, &mask, NULL) == 0);
    event.sigev_notify = SIGEV_SIGNAL;
    event.sigev_signo = SIGUSR1;
    event.sigev_value.sival_int = 12345;
    CHECK(syscall(SYS_ktimer_create, CLOCK_MONOTONIC, &event, &id) == 0);
    spec = (struct itimerspec){{0, 10000000}, {0, 10000000}};
    CHECK(syscall(SYS_ktimer_settime, id, 0, &spec, NULL) == 0);
    CHECK(usleep(90000) == 0);
    CHECK(sigtimedwait(&mask, &info, &wait) == SIGUSR1);
    CHECK(info.si_code == SI_TIMER && info.si_timerid == id && info.si_value.sival_int == 12345);
    CHECK(info.si_overrun > 0 && syscall(SYS_ktimer_getoverrun, id) == info.si_overrun);
    spec = (struct itimerspec){{0, 0}, {0, 0}};
    CHECK(syscall(SYS_ktimer_settime, id, 0, &spec, &out) == 0 && out.it_interval.tv_nsec == 10000000);
    CHECK(syscall(SYS_ktimer_delete, id) == 0);

    event.sigev_notify = SIGEV_THREAD_ID;
    event.sigev_notify_thread_id = tid;
    event.sigev_value.sival_int = 5678;
    CHECK(syscall(SYS_ktimer_create, CLOCK_MONOTONIC, &event, &id) == 0);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &spec.it_value) == 0);
    struct timespec offset = {0, 20000000};
    timespecadd(&spec.it_value, &offset, &spec.it_value);
    CHECK(syscall(SYS_ktimer_settime, id, TIMER_ABSTIME, &spec, NULL) == 0);
    CHECK(sigtimedwait(&mask, &info, &wait) == SIGUSR1 && info.si_value.sival_int == 5678);
    CHECK(syscall(SYS_ktimer_gettime, id, &out) == 0 && !timespecisset(&out.it_value));
    CHECK(syscall(SYS_ktimer_delete, id) == 0);

    // With no sigevent, the kernel chooses SIGALRM and uses the ID as
    // the sigval. Check the actual handler frame, as well as the copied
    // siginfo_t returned by sigtimedwait above.
    struct sigaction action = { .sa_sigaction = capture, .sa_flags = SA_SIGINFO };
    sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGALRM, &action, NULL) == 0);
    CHECK(syscall(SYS_ktimer_create, CLOCK_REALTIME, NULL, &id) == 0);
    spec = (struct itimerspec){{0, 0}, {0, 10000000}};
    CHECK(syscall(SYS_ktimer_settime, id, 0, &spec, NULL) == 0);
    if (!caught)
        (void)sigtimedwait(&mask, &info, &wait);
    CHECK(caught && source == id && payload == id);
    CHECK(syscall(SYS_ktimer_delete, id) == 0);
    CHECK(stopped_timer(SIGCONT, 0) == 0);
    CHECK(stopped_timer(SIGCONT, 1) == 0);
    CHECK(stopped_timer(SIGKILL, 0) == 0);
    puts("posixtimer probe passed");
    return 0;
}
