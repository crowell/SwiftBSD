// FreeBSD 15.2 synchronous signal waits, process queues and thread targeting.
#include <sys/time.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include "job.h"

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "sigwait line %d failed (%s), errno %d\n",       \
            __LINE__, #test, errno);                                    \
        exit(1);                                                        \
    }                                                                   \
} while (0)

static sigset_t watched;
static const struct timespec limit = { .tv_sec = 3 };
static int ready[2], queued;
static volatile sig_atomic_t received, origin, payload, sender;

static void
capture(int sig, siginfo_t *si, void *context)
{
    received = sig;
    origin = si->si_code;
    payload = si->si_value.sival_int;
    sender = si->si_pid;
}

// An external targeted signal must affect the stopped process, while
// retaining the target thread and SI_LWP sender information.
static void
thread_job(int signo)
{
    int fds[2], status;
    long tid;
    CHECK(pipe(fds) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        struct sigaction action = { .sa_sigaction = capture, .sa_flags = SA_SIGINFO };
        sigemptyset(&action.sa_mask);
        close(fds[0]);
        received = 0;
        if (sigaction(SIGCONT, &action, NULL) != 0 || thr_self(&tid) != 0 ||
            write(fds[1], &tid, sizeof(tid)) != sizeof(tid) || kill(getpid(), SIGSTOP) != 0)
            _exit(2);
        _exit(received == SIGCONT && origin == SI_LWP && sender == getppid() ? 0 : 3);
    }
    CHECK(close(fds[1]) == 0);
    CHECK(read(fds[0], &tid, sizeof(tid)) == sizeof(tid));
    CHECK(close(fds[0]) == 0);
    CHECK(waitpid(child, &status, WUNTRACED) == child);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    // A nonexistent recipient cannot resume the process.
    int missing = thr_kill2(child, 0x7fffffffL, SIGCONT) == -1 && errno == ESRCH;
    CHECK(job_result(child, signo, missing && thr_kill2(child, tid, signo) == 0));
}

static void *
waiter(void *unused)
{
    siginfo_t si;
    for (int i = 0; i < 2; ++i) {
        CHECK(write(ready[1], "R", 1) == 1);
        CHECK(sigtimedwait(&watched, &si, &limit) == queued);
        CHECK(si.si_pid == getpid() && si.si_uid == getuid() && si.si_code == SI_QUEUE);
        CHECK(si.si_value.sival_int == 101 + i);
    }
    return NULL;
}

static void
thread_wait(void)
{
    pthread_t thread;
    char token;
    CHECK(pipe(ready) == 0 && pthread_create(&thread, NULL, waiter, NULL) == 0);
    for (int i = 0; i < 2; ++i) {
        CHECK(read(ready[0], &token, 1) == 1);
        CHECK(usleep(10000) == 0);
        union sigval value = { .sival_int = 101 + i };
        if (i == 0)
            CHECK(pthread_sigqueue(thread, queued, value) == 0);
        else
            CHECK(sigqueue(getpid(), queued, value) == 0);
    }
    CHECK(pthread_join(thread, NULL) == 0);
    CHECK(close(ready[0]) == 0 && close(ready[1]) == 0);
}

int
main(void)
{
    struct timespec zero = {0}, invalid = { .tv_nsec = 1000000000 };
    struct timespec brief = { .tv_nsec = 10000000 };
    struct sigaction action = { .sa_sigaction = capture, .sa_flags = SA_SIGINFO };
    struct itimerval timer = { .it_value.tv_usec = 30000 };
    sigset_t pending, saved;
    siginfo_t si;
    int sig, status;
    pid_t self = getpid();

    queued = SIGRTMIN + 2;
    CHECK(sigemptyset(&watched) == 0 && sigaddset(&watched, SIGUSR1) == 0);
    CHECK(sigaddset(&watched, queued) == 0);
    CHECK(pthread_sigmask(SIG_BLOCK, &watched, &saved) == 0);
    CHECK(sigtimedwait(&watched, NULL, &zero) == -1 && errno == EAGAIN);
    CHECK(sigtimedwait(&watched, NULL, &invalid) == -1 && errno == EINVAL);
    CHECK(sigtimedwait(&watched, &si, &brief) == -1 && errno == EAGAIN);

    CHECK(kill(self, SIGUSR1) == 0);
    CHECK(sigpending(&pending) == 0 && sigismember(&pending, SIGUSR1) == 1);
    CHECK(sigwaitinfo(&watched, &si) == SIGUSR1 && si.si_signo == SIGUSR1);
    CHECK(si.si_pid == self && si.si_uid == getuid() && si.si_code == SI_USER);
    CHECK(pthread_kill(pthread_self(), SIGUSR1) == 0);
    CHECK(sigwait(&watched, &sig) == 0 && sig == SIGUSR1);

    union sigval value = { .sival_int = 27 };
    CHECK(sigqueue(0, queued, value) == -1 && errno == EINVAL);
    for (int i = 0; i < 3; ++i) {
        value.sival_int = 40 + i;
        CHECK(sigqueue(self, queued, value) == 0);
    }
    for (int i = 0; i < 3; ++i) {
        // FreeBSD checks pending signals before validating tv_nsec.
        CHECK(sigtimedwait(&watched, &si, &invalid) == queued);
        CHECK(si.si_code == SI_QUEUE && si.si_pid == self && si.si_uid == getuid());
        CHECK(si.si_value.sival_int == 40 + i);
    }
    CHECK(sigpending(&pending) == 0 && sigismember(&pending, queued) == 0);

    CHECK(sigemptyset(&action.sa_mask) == 0 && sigaction(SIGUSR2, &action, NULL) == 0);
    CHECK(sigqueue(self, SIGUSR2, value) == 0);
    CHECK(received == SIGUSR2 && origin == SI_QUEUE && payload == 42 && sender == self);
    CHECK(sigaction(SIGALRM, &action, NULL) == 0);
    CHECK(setitimer(ITIMER_REAL, &timer, NULL) == 0);
    CHECK(sigtimedwait(&watched, &si, &limit) == -1 && errno == EINTR && received == SIGALRM);

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        usleep(10000);
        _exit(sigqueue(self, queued, value) != 0);
    }
    CHECK(sigtimedwait(&watched, &si, &limit) == queued);
    CHECK(si.si_pid == child && si.si_code == SI_QUEUE && si.si_value.sival_int == 42);
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    thread_job(SIGCONT);
    thread_job(SIGKILL);
    thread_wait();
    CHECK(pthread_sigmask(SIG_SETMASK, &saved, NULL) == 0);
    puts("sigwait probe passed");
    return 0;
}
