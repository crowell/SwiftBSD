// FreeBSD 15.2 synchronous signal waits, process queues and thread targeting.
#include <sys/time.h>
#include <sys/wait.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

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
    thread_wait();
    CHECK(pthread_sigmask(SIG_SETMASK, &saved, NULL) == 0);
    puts("sigwait probe passed");
    return 0;
}
