// FreeBSD libsys ksem_* descriptors, distinct from libc's umtx sem_t.
#include <sys/types.h>
#include <sys/_semaphore.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define CHECK(expr) do {                                                \
    errno = 0;                                                          \
    if (!(expr)) {                                                      \
        fprintf(stderr, "ksem line %d failed (%s), errno %d\n",        \
            __LINE__, #expr, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static volatile sig_atomic_t alarmed;

static void
timeout(int signal)
{
    alarmed = signal;
}

int
main(void)
{
    semid_t id, other, fresh;
    int status, value;
    struct stat st;
    char name[64], byte;
    struct timespec end, past = {0}, invalid = {0, 1000000000};

    CHECK(ksem_init(NULL, 1) == -1 && errno == EFAULT);
    CHECK(ksem_init(&id, UINT_MAX) == -1 && errno == EINVAL);
    CHECK(ksem_init(&id, SEM_VALUE_MAX) == 0);
    CHECK(fcntl(id, F_GETFD) == FD_CLOEXEC);
    CHECK(ksem_post(id) == -1 && errno == EOVERFLOW);
    CHECK(ksem_getvalue(id, &value) == 0 && value == SEM_VALUE_MAX);
    CHECK(ksem_destroy(id) == 0);
    CHECK(ksem_init(&id, 1) == 0);
    CHECK(ksem_close(id) == -1 && errno == EINVAL);
    CHECK(read(id, &byte, 1) == -1 && errno == EOPNOTSUPP);
    CHECK(ksem_timedwait(id, &invalid) == -1 && errno == EINVAL);
    CHECK(ksem_timedwait(id, (void *)-1) == -1 && errno == EFAULT);
    CHECK(ksem_timedwait(id, &past) == 0);
    CHECK(ksem_timedwait(id, &past) == -1 && errno == ETIMEDOUT);
    CHECK(ksem_trywait(id) == -1 && errno == EAGAIN);
    CHECK(ksem_getvalue(id, NULL) == -1 && errno == EFAULT);
    CHECK(clock_gettime(CLOCK_REALTIME, &end) == 0);
    end.tv_nsec += 20000000;
    if (end.tv_nsec >= 1000000000) {
        end.tv_nsec -= 1000000000;
        end.tv_sec++;
    }
    CHECK(ksem_timedwait(id, &end) == -1 && errno == ETIMEDOUT);
    struct timespec now;
    CHECK(clock_gettime(CLOCK_REALTIME, &now) == 0 && timespeccmp(&now, &end, >=));

    // A blocked wait must release its reference when interrupted.
    struct sigaction action = { .sa_handler = timeout };
    struct itimerval timer = { .it_value = {0, 50000} };
    sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGALRM, &action, NULL) == 0);
    end.tv_sec += 3;
    CHECK(setitimer(ITIMER_REAL, &timer, NULL) == 0);
    CHECK(ksem_timedwait(id, &end) == -1 && errno == EINTR && alarmed == SIGALRM);

    other = dup(id);
    CHECK(other >= 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(close(id) == 0);
        CHECK(usleep(30000) == 0);
        CHECK(ksem_post(other) == 0 && close(other) == 0);
        _exit(0);
    }
    CHECK(clock_gettime(CLOCK_REALTIME, &end) == 0);
    end.tv_sec += 3;
    CHECK(ksem_timedwait(id, &end) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(ksem_post(other) == 0 && ksem_wait(id) == 0);
    CHECK(ksem_destroy(id) == 0);
    CHECK(ksem_post(other) == -1 && errno == EINVAL);
    CHECK(close(other) == 0);

    // The name outlives open files. Unlink detaches it without invalidating
    // existing handles, even if another semaphore takes the same name.
    snprintf(name, sizeof(name), "/swiftbsd.%d.%u", getpid(), arc4random());
    CHECK(ksem_open(&id, "relative", O_CREAT, 0600, 0) == -1 && errno == EINVAL);
    CHECK(ksem_open(&id, name, O_RDWR, 0600, 0) == -1 && errno == EINVAL);
    CHECK(ksem_open(&id, name, 0, 0, 0) == -1 && errno == ENOENT);
    umask(0027);
    CHECK(ksem_open(&id, name, O_CREAT | O_EXCL, 0666, 2) == 0);
    CHECK(fstat(id, &st) == 0 && S_ISREG(st.st_mode) && (st.st_mode & 0777) == 0640);
    CHECK(ksem_open(&other, name, O_CREAT | O_EXCL, 0600, 1) == -1 && errno == EEXIST);
    CHECK(ksem_destroy(id) == -1 && errno == EINVAL);
    CHECK(ksem_close(id) == 0 && ksem_open(&id, name, 0, 0, 0) == 0);
    CHECK(ksem_open(&other, name, O_CREAT, 0600, 9) == 0);
    CHECK(ksem_trywait(other) == 0 && ksem_getvalue(id, &value) == 0 && value == 1);
    CHECK(ksem_unlink(name) == 0);
    CHECK(ksem_unlink(name) == -1 && errno == ENOENT);
    CHECK(ksem_open(&fresh, name, O_CREAT | O_EXCL, 0600, 0) == 0);
    CHECK(ksem_unlink(name) == 0);
    CHECK(ksem_timedwait(id, NULL) == 0 && ksem_post(other) == 0);
    CHECK(ksem_getvalue(fresh, &value) == 0 && value == 0);
    CHECK(close(other) == 0 && ksem_close(id) == 0 && ksem_close(fresh) == 0);
    puts("ksem probe passed");
    return 0;
}
