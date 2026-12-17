// POSIX message queues via FreeBSD librt and the underlying file descriptor.
#include <sys/stat.h>
#include <sys/thr.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <mqueue.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "job.h"

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "mqueue line %d failed (%s), errno %d\n",        \
            __LINE__, #test, errno);                                    \
        exit(1);                                                        \
    }                                                                   \
} while (0)

static char name[64];
static pid_t owner;
static int linked;

static void
cleanup(void)
{
    if (owner == getpid() && linked)
        mq_unlink(name);
}

static struct timespec
deadline(void)
{
    struct timespec t;
    CHECK(clock_gettime(CLOCK_REALTIME, &t) == 0);
    t.tv_nsec += 35000000;
    if (t.tv_nsec >= 1000000000) {
        ++t.tv_sec;
        t.tv_nsec -= 1000000000;
    }
    return t;
}

static volatile sig_atomic_t delivered, queue_fd;

static void
continued(int signo, siginfo_t *info, void *context)
{
    (void)context;
    if (signo == SIGCONT && info->si_code == SI_MESGQ) {
        queue_fd = info->si_mqd;
        delivered = info->si_value.sival_int;
    }
}

static void
queue_job(mqd_t q, mqd_t writer, int kind, int signo)
{
    int status;
    char data[16];
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        struct sigevent event = { .sigev_notify = kind, .sigev_signo = signo };
        struct sigaction sa = { .sa_sigaction = continued, .sa_flags = SA_SIGINFO };
        sigemptyset(&sa.sa_mask);
        if (kind == SIGEV_THREAD_ID) {
            long tid;
            if (thr_self(&tid) != 0)
                _exit(2);
            event.sigev_notify_thread_id = tid;
        }
        event.sigev_value.sival_int = 321;
        if (sigaction(SIGCONT, &sa, NULL) != 0 || mq_notify(q, &event) != 0 ||
            kill(getpid(), SIGSTOP) != 0)
            _exit(3);
        _exit(delivered == 321 && queue_fd == mq_getfd_np(q) ? 0 : 4);
    }
    CHECK(waitpid(child, &status, WUNTRACED) == child);
    CHECK(WIFSTOPPED(status) && WSTOPSIG(status) == SIGSTOP);
    CHECK(job_result(child, signo, mq_send(writer, "J", 1, 0) == 0));
    CHECK(mq_receive(q, data, sizeof(data), NULL) == 1 && data[0] == 'J');
}

int
main(void)
{
    owner = getpid();
    snprintf(name, sizeof(name), "/swiftbsd-%d", owner);
    CHECK(atexit(cleanup) == 0);
    struct mq_attr a = { .mq_maxmsg = 3, .mq_msgsize = 16 }, old, attr;
    char data[16];
    unsigned prio;
    struct stat st;
    int flags = O_CREAT | O_EXCL | O_RDWR;
    CHECK(mq_open("/bad/name", flags, 0600, &a) == (mqd_t)-1 && errno == EINVAL);
    mqd_t q = mq_open(name, flags, 0600, &a);
    CHECK(q != (mqd_t)-1);
    linked = 1;
    CHECK(mq_open(name, flags, 0600, &a) == (mqd_t)-1 && errno == EEXIST);
    int fd = mq_getfd_np(q);
    CHECK(fd >= 0 && (fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0);
    CHECK(fstat(fd, &st) == 0 && S_ISFIFO(st.st_mode) && st.st_uid == geteuid());
    CHECK(mq_getattr(q, &attr) == 0 && attr.mq_curmsgs == 0);
    CHECK(attr.mq_maxmsg == 3 && attr.mq_msgsize == 16 && attr.mq_flags == 0);
    mqd_t writer = mq_open(name, O_WRONLY | O_NONBLOCK);
    CHECK(writer != (mqd_t)-1);
    CHECK(mq_receive(writer, data, sizeof(data), NULL) == -1 && errno == EBADF);
    CHECK(mq_send(writer, "a", 1, 64) == -1 && errno == EINVAL);
    CHECK(mq_send(writer, "0123456789abcdefgh", 18, 0) == -1 && errno == EMSGSIZE);
    CHECK(mq_receive(q, data, 15, NULL) == -1 && errno == EMSGSIZE);
    struct pollfd p = { .fd = fd, .events = POLLIN | POLLOUT };
    CHECK(poll(&p, 1, 0) == 1 && p.revents == POLLOUT);
    CHECK(mq_send(writer, "low", 3, 1) == 0);
    CHECK(mq_send(writer, "high", 4, 9) == 0);
    CHECK(mq_send(writer, "next", 4, 9) == 0);
    CHECK(mq_send(writer, "X", 1, 1) == -1 && errno == EAGAIN);
    CHECK(poll(&p, 1, 0) == 1 && p.revents == POLLIN);
    struct timespec end = deadline();
    CHECK(mq_timedsend(q, "X", 1, 2, &end) == -1 && errno == ETIMEDOUT);
    CHECK(mq_receive(q, data, sizeof(data), &prio) == 4 && prio == 9 && memcmp(data, "high", 4) == 0);
    CHECK(mq_receive(q, data, sizeof(data), &prio) == 4 && prio == 9 && memcmp(data, "next", 4) == 0);
    CHECK(mq_receive(q, data, sizeof(data), &prio) == 3 && prio == 1);
    end = deadline();
    CHECK(mq_timedreceive(q, data, sizeof(data), NULL, &end) == -1 && errno == ETIMEDOUT);
    attr.mq_flags = O_NONBLOCK;
    CHECK(mq_setattr(q, &attr, &old) == 0 && old.mq_flags == 0);
    CHECK(mq_receive(q, data, sizeof(data), NULL) == -1 && errno == EAGAIN);
    attr.mq_flags = 0;
    CHECK(mq_setattr(q, &attr, &old) == 0 && old.mq_flags == O_NONBLOCK);

    sigset_t set;
    siginfo_t info;
    CHECK(sigemptyset(&set) == 0 && sigaddset(&set, SIGUSR1) == 0);
    CHECK(sigprocmask(SIG_BLOCK, &set, NULL) == 0);
    struct sigevent ev = { .sigev_notify = SIGEV_SIGNAL, .sigev_signo = SIGUSR1 };
    ev.sigev_value.sival_int = 471;
    CHECK(mq_notify(q, &ev) == 0);
    CHECK(mq_notify(q, &ev) == -1 && errno == EBUSY);
    CHECK(mq_send(writer, "", 0, 3) == 0);
    struct timespec limit = { .tv_sec = 2 };
    CHECK(sigtimedwait(&set, &info, &limit) == SIGUSR1);
    CHECK(info.si_code == SI_MESGQ && info.si_mqd == fd && info.si_value.sival_int == 471);
    CHECK(mq_receive(q, data, sizeof(data), &prio) == 0 && prio == 3);
    CHECK(mq_notify(q, &ev) == 0 && mq_notify(q, NULL) == 0);
    queue_job(q, writer, SIGEV_SIGNAL, SIGCONT);
    queue_job(q, writer, SIGEV_SIGNAL, SIGKILL);
    queue_job(q, writer, SIGEV_THREAD_ID, SIGCONT);
    queue_job(q, writer, SIGEV_THREAD_ID, SIGKILL);

    CHECK(mq_unlink(name) == 0);
    linked = 0;
    CHECK(mq_open(name, O_RDONLY) == (mqd_t)-1 && errno == ENOENT);
    mqd_t replacement = mq_open(name, flags | O_NONBLOCK, 0600, &a);
    CHECK(replacement != (mqd_t)-1);
    linked = 1;
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(mq_close(q) == 0);
        CHECK(usleep(35000) == 0);
        CHECK(mq_send(writer, "child", 5, 2) == 0);
        _exit(0);
    }
    CHECK(mq_close(writer) == 0);
    CHECK(clock_gettime(CLOCK_REALTIME, &end) == 0);
    end.tv_sec += 3;
    CHECK(mq_timedreceive(q, data, sizeof(data), &prio, &end) == 5);
    CHECK(prio == 2 && memcmp(data, "child", 5) == 0);
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(mq_receive(replacement, data, sizeof(data), &prio) == -1 && errno == EAGAIN);
    CHECK(mq_close(q) == 0 && mq_close(replacement) == 0);
    CHECK(mq_unlink(name) == 0);
    linked = 0;
    puts("mqueue probe passed");
    return 0;
}
