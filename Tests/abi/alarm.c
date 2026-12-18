#include <sys/time.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <time.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do {                                               \
    if (!(expr)) {                                                     \
        fprintf(stderr, "alarm at %d failed (%s), errno %d\n",         \
            __LINE__, #expr, errno);                                   \
        return 1;                                                      \
    }                                                                  \
} while (0)

static volatile sig_atomic_t seen, user_ticks, profile_ticks;
static void
tick(int sig)
{
    if (sig == SIGALRM) ++seen;
    if (sig == SIGVTALRM) ++user_ticks;
    if (sig == SIGPROF) ++profile_ticks;
}

static int
cpu_timers(void)
{
    struct itimerval timer = { { 0, 25000 }, { 0, 120000 } }, old, off = {0};
    struct sigaction sa = { .sa_handler = tick };
    struct timespec start, now;
    sigemptyset(&sa.sa_mask);
    CHECK(sigaction(SIGVTALRM, &sa, NULL) == 0 && sigaction(SIGPROF, &sa, NULL) == 0);
    CHECK(setitimer(ITIMER_VIRTUAL, &timer, &old) == 0 && !timerisset(&old.it_value));
    CHECK(setitimer(ITIMER_PROF, &timer, &old) == 0 && !timerisset(&old.it_value));
    // Sleeping longer than the initial interval must not consume CPU time.
    CHECK(usleep(180000) == 0 && user_ticks == 0 && profile_ticks == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0)
        _exit(getitimer(ITIMER_VIRTUAL, &old) || timerisset(&old.it_value) ||
            getitimer(ITIMER_PROF, &old) || timerisset(&old.it_value));
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    do {
        for (volatile unsigned i = 0; i < 65536; ++i) {}
        CHECK(clock_gettime(CLOCK_MONOTONIC, &now) == 0);
        CHECK(now.tv_sec - start.tv_sec < 8);
    } while (user_ticks < 2 || profile_ticks < 2);
    CHECK(setitimer(ITIMER_VIRTUAL, &off, &old) == 0 && timerisset(&old.it_interval));
    CHECK(getitimer(ITIMER_VIRTUAL, &old) == 0 && !timerisset(&old.it_value));
    CHECK(setitimer(ITIMER_PROF, &off, &old) == 0 && timerisset(&old.it_interval));
    CHECK(getitimer(ITIMER_PROF, &old) == 0 && !timerisset(&old.it_value));
    return 0;
}

static int
arm(void)
{
    struct itimerval alarm = { .it_value = { 0, 40000 } };
    return setitimer(ITIMER_REAL, &alarm, NULL);
}

static int
interrupted(void)
{
    struct timespec request = { 2, 0 }, remaining = { -1, -1 };
    struct timespec *bad = (struct timespec *)(uintptr_t)1;

    CHECK(arm() == 0);
    CHECK(nanosleep(&request, &remaining) == -1 && errno == EINTR);
    CHECK(remaining.tv_sec == 1 && remaining.tv_nsec > 0 && remaining.tv_nsec < 1000000000);
    CHECK(arm() == 0);
    CHECK(nanosleep(&request, bad) == -1 && errno == EFAULT);
    CHECK(arm() == 0);
    remaining = request;
    CHECK(clock_nanosleep(CLOCK_MONOTONIC, 0, &remaining, &remaining) == EINTR);
    CHECK(remaining.tv_sec == 1 && remaining.tv_nsec > 0 && remaining.tv_nsec < 1000000000);
    CHECK(arm() == 0);
    CHECK(clock_nanosleep(CLOCK_MONOTONIC, 0, &request, bad) == EFAULT);
    struct timespec target;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &target) == 0);
    target.tv_sec += 2;
    CHECK(arm() == 0);
    CHECK(clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &target, bad) == EINTR);

    /* The sender's mapping at the same virtual address must stay intact. */
    pid_t parent = getpid();
    remaining = (struct timespec){ -1, -1 };
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (usleep(50000) || kill(parent, SIGALRM))
            _exit(1);
        _exit(remaining.tv_sec == -1 && remaining.tv_nsec == -1 ? 0 : 2);
    }
    CHECK(nanosleep(&request, &remaining) == -1 && errno == EINTR);
    CHECK(remaining.tv_sec == 1 && remaining.tv_nsec > 0 && remaining.tv_nsec < 1000000000);
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    return 0;
}

int main(void)
{
    struct sigaction sa = { .sa_handler = tick };
    struct itimerval now, old, off = {0};
    struct itimerval timer = { { 0, 25000 }, { 0, 50000 } };
    sigemptyset(&sa.sa_mask);
    CHECK(sigaction(SIGALRM, &sa, NULL) == 0);
    CHECK(getitimer(ITIMER_REAL, &now) == 0 && !timerisset(&now.it_value));
    now.it_value.tv_usec = 1000000;
    CHECK(setitimer(ITIMER_REAL, &now, NULL) == -1 && errno == EINVAL);
    CHECK(setitimer(ITIMER_REAL, &timer, &old) == 0 && !timerisset(&old.it_value));
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0)
        _exit(getitimer(ITIMER_REAL, &now) != 0 || timerisset(&now.it_value));
    int status;
    pid_t waited;
    do { waited = waitpid(pid, &status, 0); } while (waited == -1 && errno == EINTR);
    CHECK(waited == pid && status == 0);
    for (int i = 0; i < 8 && seen < 2; ++i)
        usleep(150000);
    CHECK(seen >= 2);
    CHECK(setitimer(ITIMER_REAL, &off, &old) == 0 && timerisset(&old.it_interval));
    CHECK(getitimer(ITIMER_REAL, &now) == 0 && !timerisset(&now.it_interval));
    CHECK(alarm(5) == 0);
    CHECK(alarm(0) > 0);
    CHECK(interrupted() == 0);
    CHECK(cpu_timers() == 0);
    puts("alarm probe passed");
    return 0;
}
