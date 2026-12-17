/* Linked dynamically against the release's libthr and libc. */
#include <errno.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/thr.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "pthread check failed at %d (%s), errno %d\n", \
            __LINE__, #expr, errno); \
        exit(1); \
    } \
} while (0)

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gate = PTHREAD_COND_INITIALIZER;
static pthread_rwlock_t access_lock = PTHREAD_RWLOCK_INITIALIZER;
static sem_t ready;
static int go, count;
static _Thread_local volatile int local = 47;
static _Thread_local volatile sig_atomic_t received;
static long parked_tid;

static void
handle(int signal)
{
    received = signal;
}

static void *
parked(void *unused)
{
    sigset_t set;
    const struct timespec timeout = { .tv_sec = 5 };
    const struct timespec zero = { 0 };

    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    CHECK(pthread_sigmask(SIG_BLOCK, &set, NULL) == 0);
    CHECK(thr_self(&parked_tid) == 0);
    CHECK(sem_post(&ready) == 0);
    // A wake sent after sem_post but before thr_suspend is remembered.
    CHECK(thr_suspend(&timeout) == 0);
    CHECK(received == 0);
    CHECK(pthread_sigmask(SIG_UNBLOCK, &set, NULL) == 0);
    CHECK(received == SIGUSR1);
    CHECK(thr_suspend(&zero) == -1 && errno == ETIMEDOUT);
    return unused;
}

static void *
process_signal(void *wait)
{
    sigset_t set;

    if (wait != NULL) {
        // The parent keeps SIGUSR1 blocked. A process-directed signal must
        // find this waiter, even when it arrives before sigsuspend.
        sigemptyset(&set);
        CHECK(sem_post(&ready) == 0);
        CHECK(sigsuspend(&set) == -1 && errno == EINTR);
    } else {
        CHECK(sigpending(&set) == 0 && sigismember(&set, SIGUSR1) == 1);
        CHECK(pthread_sigmask(SIG_UNBLOCK, &set, NULL) == 0);
    }
    CHECK(received == SIGUSR1);
    return NULL;
}

static void
thread_arguments(void)
{
    const struct timespec zero = { 0 }, negative = { .tv_sec = -1 };
    struct thr_param param = { .flags = 8 };
    long tid;

    // A short thr_param still supplies its last partial field.
    CHECK(thr_new(&param, 65) == -1 && errno == EINVAL);
    param.flags = 0;
    ((unsigned char *)&param.rtp)[0] = 1;
    CHECK(thr_new(&param, 73) == -1 && errno == EOPNOTSUPP);
    CHECK(thr_self(&tid) == 0 && thr_wake(tid) == 0);
    CHECK(thr_suspend(&negative) == -1 && errno == EINVAL);
    CHECK(thr_suspend(&zero) == 0);
    CHECK(thr_suspend(&zero) == -1 && errno == ETIMEDOUT);
}

static void *
worker(void *arg)
{
    CHECK(local == 47);
    local = *(int *)arg;
    CHECK(sem_post(&ready) == 0);
    CHECK(pthread_mutex_lock(&lock) == 0);
    CHECK(sem_post(&ready) == 0);
    while (!go)
        CHECK(pthread_cond_wait(&gate, &lock) == 0);
    ++count;
    CHECK(pthread_mutex_unlock(&lock) == 0);
    CHECK(sem_post(&ready) == 0);
    CHECK(pthread_rwlock_rdlock(&access_lock) == 0);
    CHECK(local == *(int *)arg && count == 2);
    CHECK(pthread_rwlock_unlock(&access_lock) == 0);
    return arg;
}

int
main(void)
{
    pthread_t threads[2];
    struct sigaction action = { .sa_handler = handle };
    sigset_t set;
    int args[] = { 1, 2 };
    struct timespec limit;
    void *result;

    puts("pthread probe started");
    thread_arguments();
    local = 99;
    CHECK(sem_init(&ready, 0, 0) == 0);
    CHECK(pthread_rwlock_wrlock(&access_lock) == 0);
    CHECK(pthread_mutex_lock(&lock) == 0);
    for (int i = 0; i < 2; ++i)
        CHECK(pthread_create(&threads[i], NULL, worker, &args[i]) == 0);
    CHECK(sem_wait(&ready) == 0 && sem_wait(&ready) == 0);
    CHECK(pthread_mutex_unlock(&lock) == 0);
    CHECK(sem_wait(&ready) == 0 && sem_wait(&ready) == 0);
    CHECK(pthread_mutex_lock(&lock) == 0);
    go = 1;
    CHECK(pthread_cond_broadcast(&gate) == 0);
    CHECK(pthread_mutex_unlock(&lock) == 0);
    CHECK(sem_wait(&ready) == 0 && sem_wait(&ready) == 0);
    CHECK(pthread_rwlock_unlock(&access_lock) == 0);
    for (int i = 0; i < 2; ++i) {
        CHECK(pthread_join(threads[i], &result) == 0);
        CHECK(result == &args[i]);
    }
    CHECK(local == 99 && count == 2);
    sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    CHECK(pthread_create(&threads[0], NULL, parked, NULL) == 0);
    CHECK(sem_wait(&ready) == 0);
    CHECK(pthread_kill(threads[0], SIGUSR1) == 0);
    CHECK(thr_wake(parked_tid) == 0);
    CHECK(pthread_join(threads[0], NULL) == 0 && received == 0);
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    CHECK(pthread_sigmask(SIG_BLOCK, &set, NULL) == 0);
    CHECK(kill(getpid(), SIGUSR1) == 0);
    CHECK(pthread_create(&threads[0], NULL, process_signal, NULL) == 0);
    CHECK(pthread_join(threads[0], NULL) == 0);
    CHECK(pthread_create(&threads[0], NULL, process_signal, &go) == 0);
    CHECK(sem_wait(&ready) == 0);
    CHECK(kill(getpid(), SIGUSR1) == 0);
    CHECK(pthread_join(threads[0], NULL) == 0);
    CHECK(pthread_sigmask(SIG_UNBLOCK, &set, NULL) == 0 && received == 0);
    CHECK(clock_gettime(CLOCK_REALTIME, &limit) == 0);
    limit.tv_nsec += 20000000;
    if (limit.tv_nsec >= 1000000000) {
        ++limit.tv_sec;
        limit.tv_nsec -= 1000000000;
    }
    CHECK(sem_timedwait(&ready, &limit) == -1 && errno == ETIMEDOUT);
    CHECK(pthread_mutex_lock(&lock) == 0);
    CHECK(pthread_cond_timedwait(&gate, &lock, &limit) == ETIMEDOUT);
    CHECK(pthread_mutex_unlock(&lock) == 0);
    CHECK(sem_destroy(&ready) == 0);
    puts("pthread probe passed");
    return 0;
}
