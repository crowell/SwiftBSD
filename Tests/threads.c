/* Linked dynamically against the release's libthr and libc. */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/eventfd.h>
#include <sys/param.h>
#include <sys/rtprio.h>
#include <sys/sysctl.h>
#include <sys/thr.h>
#include <sys/timerfd.h>
#include <sys/user.h>
#include <sys/uio.h>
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

// GENERIC dynamically reprioritizes timeshare threads. SwiftBSD keeps
// the requested priority fixed, which must round-trip exactly here.
static int
timeshare(unsigned actual, unsigned requested)
{
    return getenv("STOCK_FREEBSD_TEST") ? actual <= 167 : actual == requested;
}

static void
thread_info(void)
{
    int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    struct kinfo_proc rows[2];
    struct rtprio original, value = { RTP_PRIO_NORMAL, 13 };
    size_t length = sizeof(rows);
    long tid;

    CHECK(thr_self(&tid) == 0);
    CHECK(thr_set_name(parked_tid, "abcdefghijklmnopqrstuv") == 0);
    CHECK(rtprio_thread(RTP_LOOKUP, 0, &original) == 0);
    CHECK(rtprio_thread(RTP_SET, tid, &value) == 0);
    value.prio = 5;
    CHECK(rtprio_thread(RTP_SET, parked_tid, &value) == 0);
    CHECK(rtprio(RTP_LOOKUP, 0, &value) == 0 && timeshare(value.prio, 13));
    CHECK(rtprio(RTP_LOOKUP, getpid(), &value) == 0 && timeshare(value.prio, 5));
    CHECK(sysctl(mib, 4, rows, &length, NULL, 0) == 0 && length == sizeof(rows[0]));
    CHECK(rows[0].ki_numthreads == 2);
    mib[2] |= KERN_PROC_INC_THREAD;
    length = sizeof(rows);
    CHECK(sysctl(mib, 4, rows, &length, NULL, 0) == 0 && length == sizeof(rows));
    int i = rows[0].ki_tid == tid ? 1 : 0;
    CHECK(rows[i].ki_tid == parked_tid && rows[1 - i].ki_tid == tid);
    CHECK(strcmp(rows[i].ki_tdname, "abcdefghijklmnop") == 0);
    CHECK(strcmp(rows[i].ki_moretdname, "qrs") == 0);
    CHECK(timeshare(rows[i].ki_pri.pri_user - PRI_MIN_TIMESHARE, 5));
    CHECK(timeshare(rows[1 - i].ki_pri.pri_user - PRI_MIN_TIMESHARE, 13));
    CHECK(thr_set_name(parked_tid, NULL) == 0);
    CHECK(sysctl(mib, 4, rows, &length, NULL, 0) == 0 && rows[i].ki_tdname[0] == 0);
    value.prio = 27;
    CHECK(rtprio(RTP_SET, getpid(), &value) == 0);
    CHECK(rtprio_thread(RTP_LOOKUP, tid, &value) == 0 && timeshare(value.prio, 27));
    CHECK(rtprio_thread(RTP_SET, tid, &original) == 0);
}

static void
handle(int signal)
{
    received = signal;
}

// libgtop_server2 writes an entire 65,648-byte response in one call.
// Exercise multiple ring wraps on both SwiftBSD and FreeBSD, including
// a final short chunk and reads that straddle the end of the ring.
static unsigned char payload[256 * 1024 + 17];
struct writer {
    int fd;
    ssize_t written;
    int signal;
    struct iovec *iov;
};

static void *
send_payload(void *args)
{
    struct writer *w = args;
    w->written = w->iov ? writev(w->fd, w->iov, 1024) :
        write(w->fd, payload, sizeof(payload));
    w->signal = received;
    return NULL;
}

struct pending_read {
    int fd;
    long tid;
    uint64_t value;
};

static void *
receive_counter(void *arg)
{
    struct pending_read *op = arg;
    CHECK(thr_self(&op->tid) == 0 && sem_post(&ready) == 0);
    CHECK(read(op->fd, &op->value, sizeof(op->value)) == sizeof(op->value));
    return NULL;
}

// Observe the actual sleep before replacing the descriptor. A barrier
// before read alone cannot prove the kernel has acquired its reference.
static void
blocked_counter(void)
{
    alarm(15);
    for (int cancel = 0; cancel <= 1; ++cancel) {
        pthread_t thread;
        struct pending_read op = { .fd = eventfd(0, 0) };
        int held = dup(op.fd), replacement = eventfd(33, EFD_NONBLOCK);
        CHECK(op.fd >= 0 && held >= 0 && replacement >= 0);
        CHECK(pthread_create(&thread, NULL, receive_counter, &op) == 0 && sem_wait(&ready) == 0);
        for (int i = 0; ; ++i) {
            int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID | KERN_PROC_INC_THREAD, getpid() };
            struct kinfo_proc rows[4];
            size_t size = sizeof(rows);
            CHECK(i < 2000 && sysctl(mib, 4, rows, &size, NULL, 0) == 0);
            size_t j;
            for (j = 0; j < size / sizeof(rows[0]); j++)
                if (rows[j].ki_tid == op.tid && rows[j].ki_stat == 3 /* SSLEEP */) break;
            if (j < size / sizeof(rows[0])) break;
            usleep(1000);
        }
        CHECK(dup2(replacement, op.fd) == op.fd);
        if (cancel) CHECK(pthread_cancel(thread) == 0);
        else CHECK(eventfd_write(held, 77) == 0);
        void *result;
        CHECK(pthread_join(thread, &result) == 0);
        CHECK(cancel ? result == PTHREAD_CANCELED : result == NULL && op.value == 77);
        uint64_t untouched;
        CHECK(eventfd_read(replacement, &untouched) == 0 && untouched == 33);
        CHECK(close(held) == 0 && close(replacement) == 0 && close(op.fd) == 0);
    }
    alarm(0);
}

static void
pipe_progress(void)
{
    struct sigaction action = { .sa_handler = handle, .sa_flags = SA_RESTART };
    struct sigaction original;
    int p[2];

    sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1, &action, &original) == 0);
    for (size_t i = 0; i < sizeof(payload); ++i)
        payload[i] = (i ^ (i >> 8) ^ (i >> 16)) & 255;
    enum { DRAIN, INTERRUPT, CLOSE_READER };
    for (int trial = 0; trial < 6; ++trial) {
        int mode = trial % 3;
        unsigned char chunk[3071];
        struct iovec parts[1024] = {0};
        // Split inside a ring fill, across descriptor pages and around
        // empty entries. Only the final element contains the suffix.
        parts[0] = (struct iovec){payload, 8119};
        parts[258] = (struct iovec){payload + 8119, 90001};
        parts[515] = (struct iovec){payload + 98120, 70000};
        parts[1023] = (struct iovec){payload + 168120, sizeof(payload) - 168120};
        pthread_t thread;
        CHECK(pipe(p) == 0);
        struct writer w = { .fd = p[1], .iov = trial >= 3 ? parts : NULL };
        CHECK(pthread_create(&thread, NULL, send_payload, &w) == 0);
        struct pollfd incoming = { .fd = p[0], .events = POLLIN };
        CHECK(poll(&incoming, 1, 5000) == 1 && (incoming.revents & POLLIN));
        // The first bytes prove that writev imported the table. A retry
        // must neither reread these user descriptors nor replay the prefix.
        if (w.iov) memset(parts, 0, sizeof(parts));
        if (mode == INTERRUPT)
            CHECK(pthread_kill(thread, SIGUSR1) == 0);
        if (mode == CLOSE_READER) {
            CHECK(read(p[0], chunk, 1) == 1 && chunk[0] == payload[0]);
            CHECK(close(p[0]) == 0);
        }
        // The blocked syscall keeps its file even if its fd is reused.
        int replacement[2];
        CHECK(pipe(replacement) == 0);
        CHECK(dup2(replacement[1], p[1]) == p[1]);
        size_t total = 0;
        if (mode != CLOSE_READER) {
            ssize_t n;
            while ((n = read(p[0], chunk, sizeof(chunk))) > 0) {
                CHECK(total + n <= sizeof(payload) && memcmp(chunk, payload + total, n) == 0);
                total += n;
            }
            CHECK(n == 0 && close(p[0]) == 0);
        }
        CHECK(pthread_join(thread, NULL) == 0);
        CHECK(w.signal == (mode == INTERRUPT ? SIGUSR1 : 0));
        if (mode == DRAIN)
            CHECK(w.written == sizeof(payload));
        else
            CHECK(w.written > 0 && w.written < sizeof(payload));
        if (mode != CLOSE_READER)
            CHECK(total == w.written);
        CHECK(close(p[1]) == 0 && close(replacement[1]) == 0);
        CHECK(read(replacement[0], chunk, 1) == 0 && close(replacement[0]) == 0);
    }
    CHECK(sigaction(SIGUSR1, &original, NULL) == 0);
    CHECK(pipe(p) == 0 && fcntl(p[1], F_SETFL, O_NONBLOCK) == 0);
    ssize_t n = write(p[1], payload, sizeof(payload));
    CHECK(n > 0 && n < sizeof(payload));
    CHECK(close(p[0]) == 0 && close(p[1]) == 0);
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
    struct rtprio value;
    CHECK(rtprio_thread(RTP_LOOKUP, 0, &value) == 0 && timeshare(value.prio, 27));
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

static void *
explicit_normal(void *unused)
{
    struct rtprio priority;
    CHECK(rtprio_thread(RTP_LOOKUP, 0, &priority) == 0);
    CHECK(priority.type == RTP_PRIO_NORMAL && timeshare(priority.prio, 39));
    return unused;
}

static void *
explicit_fifo(void *unused)
{
    struct rtprio priority;
    struct sched_param sched;
    CHECK(rtprio_thread(RTP_LOOKUP, 0, &priority) == 0);
    CHECK(priority.type == RTP_PRIO_FIFO && priority.prio == 20);
    CHECK(sched_getscheduler(0) == SCHED_FIFO);
    CHECK(sched_getparam(0, &sched) == 0 && sched.sched_priority == 11);
    // An explicit process ID selects the first live thread, here the parent.
    CHECK(sched_getscheduler(getpid()) == SCHED_OTHER);
    return unused;
}

// The serial harness queues shell commands while this probe runs. A
// real-time waiter must yield to the normal thread that wakes it even
// when terminal input is pending. Each timeout bounds a broken wakeup.
struct io_pair {
    int notify[2], data[2], timer;
};

static void *
realtime_io(void *arg)
{
    struct io_pair *io = arg;
    struct timespec limit = { .tv_sec = 2 };
    struct itimerspec long_wait = { .it_value = limit };
    struct sched_param priority = { .sched_priority = 10 };
    struct kevent change, result;
    uint64_t count;
    int queue = kqueue();
    CHECK(queue >= 0 && sched_setscheduler(0, SCHED_FIFO, &priority) == 0);
    CHECK(timerfd_settime(io->timer, 0, &long_wait, NULL) == 0);
    CHECK(write(io->notify[1], "t", 1) == 1);
    CHECK(read(io->timer, &count, sizeof(count)) == sizeof(count) && count == 1);
    EV_SET(&change, io->data[0], EVFILT_READ, EV_ADD, 0, 0, NULL);
    CHECK(write(io->notify[1], "k", 1) == 1);
    CHECK(kevent(queue, &change, 1, &result, 1, &limit) == 1);
    CHECK(result.filter == EVFILT_READ && result.ident == (uintptr_t)io->data[0]);
    CHECK(close(queue) == 0);
    return NULL;
}

static void
wake_realtime_io(void)
{
    struct io_pair io;
    struct itimerspec old, early = { .it_value = { .tv_nsec = 10000000 } };
    pthread_t thread;
    char which;
    CHECK(pipe(io.notify) == 0 && pipe(io.data) == 0);
    io.timer = timerfd_create(CLOCK_MONOTONIC, 0);
    CHECK(io.timer >= 0 && pthread_create(&thread, NULL, realtime_io, &io) == 0);
    CHECK(read(io.notify[0], &which, 1) == 1 && which == 't');
    CHECK(timerfd_settime(io.timer, 0, &early, &old) == 0);
    CHECK(old.it_value.tv_sec != 0 || old.it_value.tv_nsec != 0);
    CHECK(read(io.notify[0], &which, 1) == 1 && which == 'k');
    CHECK(write(io.data[1], "k", 1) == 1 && pthread_join(thread, NULL) == 0);
    CHECK(close(io.timer) == 0);
    for (int i = 0; i < 2; ++i)
        CHECK(close(io.notify[i]) == 0 && close(io.data[i]) == 0);
}

static void
thread_arguments(void)
{
    const struct timespec zero = { 0 }, negative = { .tv_sec = -1 };
    struct thr_param param = { .flags = 8 };
    struct rtprio original, value = { RTP_PRIO_IDLE, 0 };
    pthread_attr_t attr;
    pthread_t thread;
    long tid;

    // Poison a byte below the top one, which arm64 can ignore. Omitting
    // the final two bytes of thr_param must zero-extend the rtp pointer.
    CHECK(thr_new(&param, 65) == -1 && errno == EINVAL);
    param.flags = 0;
    param.rtp = &value;
    ((unsigned char *)&param.rtp)[6] = 0xff;
    CHECK(thr_new(&param, 80) == -1 && errno == EFAULT);
    CHECK(thr_new(&param, 78) == -1 && errno == EINVAL);
    value.type = RTP_PRIO_FIFO;
    // Root may request FIFO. Force EFAULT before creating the new thread.
    param.child_tid = (long *)1;
    int denied = geteuid() != 0 ? EPERM : EFAULT;
    CHECK(thr_new(&param, 78) == -1 && errno == denied);
    CHECK(rtprio_thread(RTP_LOOKUP, 0, &original) == 0);
    value = (struct rtprio){ RTP_PRIO_NORMAL, 39 };
    CHECK(rtprio_thread(RTP_SET, 0, &value) == 0);
    CHECK(pthread_attr_init(&attr) == 0);
    CHECK(pthread_attr_setschedpolicy(&attr, SCHED_OTHER) == 0);
    CHECK(pthread_attr_setinheritsched(&attr, PTHREAD_EXPLICIT_SCHED) == 0);
    CHECK(pthread_create(&thread, &attr, explicit_normal, NULL) == 0);
    CHECK(pthread_join(thread, NULL) == 0);
    if (geteuid() == 0) {
        struct sched_param sched = { .sched_priority = 11 };
        CHECK(pthread_attr_setschedpolicy(&attr, SCHED_FIFO) == 0);
        CHECK(pthread_attr_setschedparam(&attr, &sched) == 0);
        CHECK(pthread_create(&thread, &attr, explicit_fifo, NULL) == 0);
        CHECK(pthread_join(thread, NULL) == 0);
        CHECK(sched_getscheduler(0) == SCHED_OTHER);
    }
    CHECK(pthread_attr_destroy(&attr) == 0);
    CHECK(rtprio_thread(RTP_SET, 0, &original) == 0);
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

static const struct timespec immediate = { 0 }, deadline = { .tv_sec = 3 };

static void *
trigger(void *arg)
{
    struct kevent change;
    const struct timespec delay = { .tv_nsec = 20000000 };

    CHECK(sem_wait(&ready) == 0);
    CHECK(nanosleep(&delay, NULL) == 0);
    EV_SET(&change, 42, EVFILT_USER, 0, NOTE_TRIGGER | NOTE_FFOR | 2, 123, arg);
    CHECK(kevent(*(int *)arg, &change, 1, NULL, 0, NULL) == 0);
    return NULL;
}

static void
queue_pipes(void)
{
    int q = kqueue(), p[2], next[2];
    struct kevent changes[2], out[2];
    char byte;

    CHECK(q >= 0 && pipe(p) == 0);
    CHECK(kevent(-1, NULL, 0, out, 1, &immediate) == -1 && errno == EBADF);
    EV_SET(changes, p[0], EVFILT_READ, EV_ADD | EV_CLEAR | EV_RECEIPT, 0, 0, p);
    EV_SET(changes + 1, 999, EVFILT_READ, EV_ADD | EV_RECEIPT, 0, 0, NULL);
    CHECK(kevent(q, changes, 2, out, 2, &immediate) == 2);
    CHECK(out[0].flags == EV_ERROR && out[0].data == 0);
    CHECK(out[1].flags == EV_ERROR && out[1].data == EBADF);
    EV_SET(changes, p[1], EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, NULL);
    CHECK(kevent(q, changes, 1, out, 1, &immediate) == 1);
    CHECK(out->filter == EVFILT_WRITE && out->ident == p[1] && out->data > 0);
    CHECK(write(p[1], "a", 1) == 1);
    CHECK(kevent(q, NULL, 0, out, 1, &immediate) == 1);
    CHECK(out->filter == EVFILT_READ && out->data == 1 && out->udata == p);
    CHECK(kevent(q, NULL, 0, out, 1, &immediate) == 0);
    CHECK(write(p[1], "b", 1) == 1);
    CHECK(kevent(q, NULL, 0, out, 1, &immediate) == 1 && out->data == 2);
    // dup2 closes the watched file. Its replacement must not inherit the note.
    CHECK(pipe(next) == 0 && dup2(next[0], p[0]) == p[0]);
    CHECK(write(next[1], "c", 1) == 1);
    CHECK(kevent(q, NULL, 0, out, 1, &immediate) == 0);
    EV_SET(changes, p[0], EVFILT_READ, EV_ADD, 0, 0, next);
    CHECK(kevent(q, changes, 1, out, 1, &immediate) == 1 && out->udata == next);
    CHECK(read(p[0], &byte, 1) == 1 && byte == 'c' && close(next[1]) == 0);
    CHECK(kevent(q, NULL, 0, out, 1, &immediate) == 1 && (out->flags & EV_EOF));
    CHECK(close(next[0]) == 0 && close(p[0]) == 0 && close(p[1]) == 0 && close(q) == 0);
}

static void
queue_events(void)
{
    int q = kqueuex(KQUEUE_CLOEXEC);
    pthread_t sender;
    struct kevent change, out;
    struct timespec start, end;
    struct pollfd fd = { .fd = q, .events = POLLIN };

    CHECK(q >= 0 && fcntl(q, F_GETFD) == FD_CLOEXEC);
    EV_SET(&change, 1, EVFILT_TIMER, EV_ADD | EV_ONESHOT, NOTE_USECONDS, 20000, &q);
    CHECK(kevent(q, &change, 1, &out, 1, &deadline) == 1);
    CHECK(out.filter == EVFILT_TIMER && out.ident == 1 && out.data == 1 && out.udata == &q);
    CHECK(kevent(q, NULL, 0, &out, 1, &immediate) == 0);
    // Polling a queue must wake on its timer without consuming the event.
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    CHECK(kevent(q, &change, 1, NULL, 0, NULL) == 0);
    CHECK(poll(&fd, 1, 3000) == 1 && (fd.revents & POLLIN));
    CHECK(clock_gettime(CLOCK_MONOTONIC, &end) == 0);
    CHECK((end.tv_sec - start.tv_sec) * 1000000000L + end.tv_nsec - start.tv_nsec < 2000000000L);
    // A late read of a one-shot timer still reports exactly one expiration.
    const struct timespec late = { .tv_nsec = 40000000 };
    CHECK(nanosleep(&late, NULL) == 0);
    CHECK(kevent(q, NULL, 0, &out, 1, &immediate) == 1 && out.filter == EVFILT_TIMER);
    CHECK(out.data == 1);
    EV_SET(&change, 42, EVFILT_USER, EV_ADD | EV_KEEPUDATA, 0, 0, NULL);
    CHECK(kevent(q, &change, 1, NULL, 0, NULL) == -1 && errno == EINVAL);
    EV_SET(&change, 42, EVFILT_USER, EV_ADD | EV_CLEAR, 1, 0, NULL);
    CHECK(kevent(q, &change, 1, NULL, 0, NULL) == 0);
    CHECK(pthread_create(&sender, NULL, trigger, &q) == 0);
    CHECK(sem_post(&ready) == 0);
    CHECK(kevent(q, NULL, 0, &out, 1, &deadline) == 1);
    CHECK(out.filter == EVFILT_USER && out.ident == 42 && out.fflags == 3);
    CHECK(out.data == 123 && out.udata == &q);
    CHECK(pthread_join(sender, NULL) == 0);
    CHECK(kevent(q, NULL, 0, &out, 1, &immediate) == 0);
    EV_SET(&change, 42, EVFILT_USER, EV_KEEPUDATA, NOTE_TRIGGER | NOTE_FFCOPY | 7, 456, NULL);
    CHECK(kevent(q, &change, 1, &out, 1, &immediate) == 1);
    CHECK(out.fflags == 7 && out.data == 456 && out.udata == &q);
    CHECK(close(q) == 0);
}

// Exercise the desktop's larger peer table separately from the ordinary
// profile. Keep the workers alive until the parent has observed their
// distinct kernel TIDs, then broadcast once and join every worker.
enum { MAX_WORKERS = 256 };

static void *
hold_worker(void *arg)
{
    long *tid = arg;

    CHECK(thr_self(tid) == 0 && *tid > 0);
    CHECK(local == 47);
    local = (int)*tid;
    CHECK(pthread_mutex_lock(&lock) == 0);
    CHECK(sem_post(&ready) == 0);
    while (!go)
        CHECK(pthread_cond_wait(&gate, &lock) == 0);
    CHECK(local == *tid);
    ++count;
    CHECK(pthread_mutex_unlock(&lock) == 0);
    return arg;
}

static void
many_threads(int workers)
{
    pthread_t threads[MAX_WORKERS];
    pthread_attr_t attr;
    long tids[MAX_WORKERS + 1];
    int mib[] = { CTL_KERN, KERN_PROC, KERN_PROC_PID | KERN_PROC_INC_THREAD, getpid() };
    struct kinfo_proc *rows;
    size_t length = sizeof(*rows) * (workers + 1);
    void *result;

    CHECK((rows = calloc(workers + 1, sizeof(*rows))) != NULL);
    CHECK(thr_self(&tids[workers]) == 0);
    CHECK(sem_init(&ready, 0, 0) == 0);
    CHECK(pthread_attr_init(&attr) == 0);
    CHECK(pthread_attr_setstacksize(&attr, 128 * 1024) == 0);
    for (int i = 0; i < workers; ++i) {
        int error = pthread_create(&threads[i], &attr, hold_worker, &tids[i]);
        if (error != 0) {
            fprintf(stderr, "pthread_create worker %d: %s\n", i + 1, strerror(error));
            exit(1);
        }
    }
    CHECK(pthread_attr_destroy(&attr) == 0);
    for (int i = 0; i < workers; ++i)
        CHECK(sem_wait(&ready) == 0);
    // Each worker posts under lock. Acquiring it here means the last one
    // has also reached pthread_cond_wait, regardless of scheduling order.
    CHECK(pthread_mutex_lock(&lock) == 0 && count == 0 && local == 47);
    CHECK(sysctl(mib, 4, rows, &length, NULL, 0) == 0);
    CHECK(length == sizeof(*rows) * (workers + 1));
    for (int i = 0; i <= workers; ++i) {
        int matches = 0;
        CHECK(rows[i].ki_pid == getpid() && rows[i].ki_numthreads == workers + 1);
        for (int j = 0; j < i; ++j)
            CHECK(tids[i] != tids[j]);
        for (int j = 0; j <= workers; ++j)
            matches += rows[j].ki_tid == tids[i];
        CHECK(matches == 1);
    }
    go = 1;
    CHECK(pthread_cond_broadcast(&gate) == 0);
    CHECK(pthread_mutex_unlock(&lock) == 0);
    for (int i = 0; i < workers; ++i)
        CHECK(pthread_join(threads[i], &result) == 0 && result == &tids[i]);
    CHECK(count == workers && local == 47);
    CHECK(sem_destroy(&ready) == 0);
    free(rows);
    printf("pthread%d probe passed\n", workers);
}

int
main(int argc, char **argv)
{
    pthread_t threads[2];
    struct sigaction action = { .sa_handler = handle };
    sigset_t set;
    int args[] = { 1, 2 };
    struct timespec limit;
    void *result;

    if (argc == 2 && strcmp(argv[1], "--threads80") == 0) {
        many_threads(80);
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "--threads256") == 0) {
        many_threads(256);
        return 0;
    }
    puts("pthread probe started");
    thread_arguments();
    puts("pthread arguments passed");
    if (geteuid() == 0)
        wake_realtime_io();
    puts("pthread realtime IO passed");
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
    puts("pthread workers passed");
    sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    CHECK(pthread_create(&threads[0], NULL, parked, NULL) == 0);
    CHECK(sem_wait(&ready) == 0);
    thread_info();
    CHECK(pthread_kill(threads[0], SIGUSR1) == 0);
    CHECK(thr_wake(parked_tid) == 0);
    CHECK(pthread_join(threads[0], NULL) == 0 && received == 0);
    // On SMP libthr can signal the joiner before the exiting kernel
    // thread has been removed from the TID lookup table.
    for (int i = 0; ; i++) {
        if (thr_set_name(parked_tid, "gone") == -1) {
            CHECK(errno == ESRCH);
            break;
        }
        CHECK(i < 1000);
        usleep(1000);
    }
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
    puts("pthread signals passed");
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
    pipe_progress();
    puts("pthread pipe passed");
    blocked_counter();
    puts("pthread blocked counter passed");
    queue_pipes();
    puts("pthread kqueue pipes passed");
    queue_events();
    CHECK(sem_destroy(&ready) == 0);
    puts("pthread probe passed");
    return 0;
}
