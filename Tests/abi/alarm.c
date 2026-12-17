#include <sys/time.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do {                                               \
    if (!(expr)) {                                                     \
        fprintf(stderr, "alarm at %d failed (%s), errno %d\n",         \
            __LINE__, #expr, errno);                                   \
        return 1;                                                      \
    }                                                                  \
} while (0)

static volatile sig_atomic_t seen;
static void tick(int sig) { if (sig == SIGALRM) ++seen; }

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
    puts("alarm probe passed");
    return 0;
}
