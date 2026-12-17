// Exercise actual FreeBSD 15.2 LP64 System V IPC, including sleeping callers.
#include <sys/msg.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "messages line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        exit(1);                                                        \
    }                                                                   \
} while (0)

struct packet {
    long type;
    char data[32];
};

static int q = -1, other = -1;
static pid_t owner;
static volatile sig_atomic_t caught;

static void
cleanup(void)
{
    if (getpid() != owner)
        return;
    if (q != -1)
        msgctl(q, IPC_RMID, NULL);
    if (other != -1)
        msgctl(other, IPC_RMID, NULL);
}

static void
receive(int sig)
{
    caught = sig;
}

static void
reap(pid_t child)
{
    int status;
    CHECK(waitpid(child, &status, 0) == child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

// The pipe orders fork and the parent's wakeup. Require the child to
// remain blocked before releasing it, and bound a failed wait with alarm.
static pid_t
blocked(int sending)
{
    int p[2], status;
    char byte;
    struct packet m = { 6, "next" };
    CHECK(pipe(p) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        close(p[0]);
        alarm(5);
        CHECK(write(p[1], "R", 1) == 1);
        if (sending)
            CHECK(msgsnd(q, &m, 4, 0) == 0);
        else
            CHECK(msgrcv(q, &m, 4, 0, 0) == -1 && errno == EIDRM);
        _exit(0);
    }
    close(p[1]);
    CHECK(read(p[0], &byte, 1) == 1);
    close(p[0]);
    CHECK(usleep(30000) == 0);
    CHECK(waitpid(child, &status, WNOHANG) == 0);
    return child;
}

int
main(void)
{
    struct msqid_ds ds;
    struct packet a = { 7, "long payload" }, b = { 4, "beta" }, out;
    owner = getpid();
    CHECK(atexit(cleanup) == 0);
    key_t key = 0x53620000 ^ owner;
    q = msgget(key, IPC_CREAT | IPC_EXCL | 0600);
    CHECK(q >= 0);
    CHECK(msgget(key, IPC_CREAT | IPC_EXCL) == -1 && errno == EEXIST);
    CHECK(msgget(key, 0600) == q);
    other = msgget(IPC_PRIVATE, 0600);
    CHECK(other >= 0 && other != q);
    CHECK(msgctl(q, IPC_STAT, &ds) == 0);
    CHECK(ds.msg_perm.key == key && ds.msg_perm.uid == geteuid());
    CHECK(ds.msg_perm.cgid == getegid() && (ds.msg_perm.mode & 0777) == 0600);
    CHECK(ds.msg_qbytes >= 16 && ds.msg_ctime > 0 && ds.msg_qnum == 0);
    CHECK(ds.msg_stime == 0 && ds.msg_rtime == 0);
    CHECK(msgctl(q, -1, NULL) == -1 && errno == EINVAL);
    CHECK(msgctl(q, IPC_SET, NULL) == -1 && errno == EFAULT);

    if (geteuid() == 0) {
        pid_t child = fork();
        CHECK(child >= 0);
        if (child == 0) {
            CHECK(setuid(65534) == 0);
            CHECK(msgget(key, 0400) == -1 && errno == EACCES);
            CHECK(msgsnd(q, &a, 1, IPC_NOWAIT) == -1 && errno == EACCES);
            CHECK(msgrcv(q, &out, 1, 0, IPC_NOWAIT) == -1 && errno == EACCES);
            CHECK(msgctl(q, IPC_STAT, &ds) == -1 && errno == EACCES);
            CHECK(msgctl(q, IPC_RMID, NULL) == -1 && errno == EACCES);
            _exit(0);
        }
        reap(child);
    }

    out.type = 0;
    CHECK(msgsnd(q, &out, 0, IPC_NOWAIT) == -1 && errno == EINVAL);
    CHECK(msgsnd(q, &a, 12, 0) == 0);
    CHECK(msgsnd(other, &a, 12, 0) == 0);
    CHECK(msgsnd(q, &b, 4, 0) == 0);
    CHECK(msgctl(q, IPC_STAT, &ds) == 0);
    CHECK(ds.msg_cbytes == 16 && ds.msg_qnum == 2 && ds.msg_lspid == owner);
    CHECK(ds.msg_stime > 0 && ds.__msg_first == NULL && ds.__msg_last == NULL);
    CHECK(msgrcv(q, &out, 3, 7, IPC_NOWAIT) == -1 && errno == E2BIG);
    CHECK(msgrcv(q, &out, 3, -8, MSG_NOERROR | IPC_NOWAIT) == 3);
    CHECK(out.type == 7 && memcmp(out.data, "lon", 3) == 0);
    CHECK(msgrcv(q, &out, 4, 4, IPC_NOWAIT) == 4 && out.type == 4);
    CHECK(memcmp(out.data, b.data, 4) == 0);
    CHECK(msgrcv(q, &out, 4, 0, IPC_NOWAIT) == -1 && errno == ENOMSG);
    CHECK(msgrcv(other, &out, 12, 0, IPC_NOWAIT) == 12);
    CHECK(out.type == 7 && memcmp(out.data, a.data, 12) == 0);
    CHECK(msgsnd(q, &b, 0, 0) == 0);
    CHECK(msgrcv(q, &out, 0, 0, IPC_NOWAIT) == 0 && out.type == 4);

#ifdef __amd64__
    // Only amd64 GENERIC enables COMPAT_FREEBSD7. In msqid_ds_old,
    // msg_qnum and msg_qbytes are LP64 words six and seven.
    unsigned long legacy[19];
    CHECK(syscall(SYS_msgsys, 1, key, 0600, 0, 0, 0) == q);
    CHECK(syscall(SYS_msgsys, 2, q, &b, 4L, IPC_NOWAIT, 0) == 0);
    CHECK(syscall(SYS_freebsd7_msgctl, q, IPC_STAT, legacy) == 0);
    CHECK(legacy[6] == 1 && legacy[7] == ds.msg_qbytes);
    CHECK(syscall(SYS_msgsys, 3, q, &out, 4L, 4L, IPC_NOWAIT) == 4);
    CHECK(out.type == 4 && memcmp(out.data, b.data, 4) == 0);
#endif

    CHECK(msgctl(q, IPC_STAT, &ds) == 0);
    CHECK(ds.msg_rtime > 0 && ds.msg_lrpid == owner);
    ds.msg_qbytes = 0;
    CHECK(msgctl(q, IPC_SET, &ds) == -1 && errno == EINVAL);
    ds.msg_qbytes = 4;
    ds.msg_perm.mode = 0640;
    CHECK(msgctl(q, IPC_SET, &ds) == 0);
    CHECK(msgsnd(q, &a, 5, IPC_NOWAIT) == -1 && errno == EINVAL);
    CHECK(msgsnd(q, &a, 4, 0) == 0);
    CHECK(msgsnd(q, &b, 1, IPC_NOWAIT) == -1 && errno == EAGAIN);
    pid_t child = blocked(1);
    CHECK(msgrcv(q, &out, 4, 0, IPC_NOWAIT) == 4 && out.type == 7);
    reap(child);
    CHECK(msgctl(q, IPC_STAT, &ds) == 0);
    CHECK(ds.msg_lspid == child && ds.msg_qbytes == 4 && (ds.msg_perm.mode & 0777) == 0640);
    CHECK(msgrcv(q, &out, 4, 0, IPC_NOWAIT) == 4 && out.type == 6);
    CHECK(memcmp(out.data, "next", 4) == 0);

    child = blocked(0);
    int stale = q;
    CHECK(msgctl(q, IPC_RMID, NULL) == 0);
    q = msgget(key, IPC_CREAT | IPC_EXCL | 0600);
    CHECK(q >= 0 && q != stale);
    reap(child);
    CHECK(msgctl(stale, IPC_STAT, &ds) == -1 && errno == EINVAL);
    CHECK(msgctl(q, IPC_RMID, NULL) == 0);
    q = -1;
    CHECK(msgget(key, 0) == -1 && errno == ENOENT);

    struct sigaction action = { .sa_handler = receive };
    struct itimerval timer = { .it_value = { .tv_usec = 40000 } };
    CHECK(sigemptyset(&action.sa_mask) == 0);
    CHECK(sigaction(SIGALRM, &action, NULL) == 0);
    CHECK(setitimer(ITIMER_REAL, &timer, NULL) == 0);
    CHECK(msgrcv(other, &out, 4, 0, 0) == -1 && errno == EINTR && caught == SIGALRM);
    CHECK(msgctl(other, IPC_RMID, NULL) == 0);
    other = -1;
    puts("messages probe passed");
    return 0;
}
