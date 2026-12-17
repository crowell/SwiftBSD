// The 15.2 headers expose the wire layouts with COMPAT_FREEBSD7.
// Whether the running kernel registers these calls depends on its CPU.
#define COMPAT_FREEBSD7
#include <sys/types.h>
#include <sys/ipc.h>
#include <sys/msg.h>
#include <sys/sem.h>
#include <sys/shm.h>
#include <sys/syscall.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "ipcmux line %d: %s, errno %d\n", __LINE__, #expr, errno); \
    goto fail; \
} } while (0)

int
main(void)
{
    int s = -1, q = -1, h = -1;
    key_t key = 0x71230000 | getpid();
    CHECK(signal(SIGSYS, SIG_IGN) != SIG_ERR);
    // Native shmsys is i386-only. Its syscall number is still reserved.
    CHECK(syscall(SYS_shmsys, 3, IPC_PRIVATE, 4096, 0600) == -1 && errno == ENOSYS);
#if defined(__amd64__)
    _Static_assert(sizeof(struct semid_ds_old) == 104, "semid_ds_old");
    _Static_assert(sizeof(struct msqid_ds_old) == 152, "msqid_ds_old");
    _Static_assert(sizeof(struct shmid_ds_old) == 72, "shmid_ds_old");
    struct semid_ds_old sem;
    struct msqid_ds_old msg;
    struct shmid_ds_old shm;
    CHECK(syscall(SYS_semsys, -1, 0, 0, 0, 0) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_semsys, 3, 0, 0, 0, 0) == -1 && errno == EINVAL);
    s = syscall(SYS_semsys, 1, key, 2, IPC_CREAT | IPC_EXCL | 0600, 0);
    CHECK(s >= 0 && semget(key, 0, 0) == s);
    union semun_old arg = { .val = 2 };
    CHECK(syscall(SYS_semsys, 0, s, 1, SETVAL, &arg) == 0);
    struct sembuf op = {1, -1, IPC_NOWAIT};
    CHECK(syscall(SYS_semsys, 2, s, &op, 1UL, 0) == 0 && semctl(s, 1, GETVAL) == 1);
    arg.buf = &sem;
    CHECK(syscall(SYS_semsys, 0, s, 0, IPC_STAT, &arg) == 0);
    CHECK(sem.sem_nsems == 2 && sem.sem_perm.key == key && sem.sem_otime > 0 && sem.sem_ctime > 0);
    sem.sem_perm.mode = 0640;
    CHECK(syscall(SYS_semsys, 0, s, 0, IPC_SET, &arg) == 0);
    CHECK(syscall(SYS_freebsd7___semctl, s, 0, IPC_STAT, &arg) == 0 && (sem.sem_perm.mode & 0777) == 0640);
    CHECK(syscall(SYS_semsys, 0, s, 0, IPC_RMID, NULL) == 0);
    s = -1;

    struct { long type; char text[8]; } sent = {7, "queue"}, received;
    CHECK(syscall(SYS_msgsys, 4, 0, 0, 0, 0, 0) == -1 && errno == EINVAL);
    q = syscall(SYS_msgsys, 1, key, IPC_CREAT | IPC_EXCL | 0600, 0, 0, 0);
    CHECK(q >= 0 && msgget(key, 0) == q);
    CHECK(syscall(SYS_msgsys, 2, q, &sent, 6UL, IPC_NOWAIT, 0) == 0);
    CHECK(syscall(SYS_msgsys, 0, q, IPC_STAT, &msg, 0, 0) == 0);
    CHECK(msg.msg_qnum == 1 && msg.msg_cbytes == 6 && msg.msg_lspid == getpid() && msg.msg_perm.key == key);
    msg.msg_qbytes = 10;
    CHECK(syscall(SYS_msgsys, 0, q, IPC_SET, &msg, 0, 0) == 0);
    CHECK(syscall(SYS_msgsys, 2, q, &sent, 6UL, IPC_NOWAIT, 0) == -1 && errno == EAGAIN);
    CHECK(syscall(SYS_msgsys, 3, q, &received, 8UL, 7L, IPC_NOWAIT) == 6);
    CHECK(received.type == 7 && memcmp(received.text, sent.text, 6) == 0);
    CHECK(syscall(SYS_msgsys, 3, q, &received, 8UL, 7L, IPC_NOWAIT) == -1 && errno == ENOMSG);
    CHECK(syscall(SYS_msgsys, 0, q, IPC_RMID, NULL, 0, 0) == 0);
    q = -1;
#else
    CHECK(syscall(SYS_semsys, 1, IPC_PRIVATE, 1, 0600, 0) == -1 && errno == ENOSYS);
    CHECK(syscall(SYS_msgsys, 1, IPC_PRIVATE, 0600, 0, 0, 0) == -1 && errno == ENOSYS);
    CHECK(syscall(SYS_freebsd7___semctl, -1, 0, GETVAL, NULL) == -1 && errno == ENOSYS);
    CHECK(syscall(SYS_freebsd7_msgctl, -1, IPC_STAT, NULL) == -1 && errno == ENOSYS);
#endif

    // The direct COMPAT_FREEBSD7 shmctl is separate from shmsys.
    h = shmget(key, 4096, IPC_CREAT | IPC_EXCL | 0600);
    CHECK(h >= 0);
    char *a = shmat(h, NULL, 0);
    CHECK(a != (void *)-1);
    *a = 42;
    char *b = shmat(h, NULL, SHM_RDONLY);
    CHECK(b != (void *)-1 && *b == 42);
    CHECK(syscall(SYS_shmctl, -1, IPC_SET, NULL) == -1 && errno == EFAULT);
    struct shmid_ds current;
    CHECK(shmctl(h, IPC_STAT, &current) == 0 && current.shm_nattch == 2);
#if defined(__amd64__)
    CHECK(syscall(SYS_freebsd7_shmctl, h, IPC_STAT, &shm) == 0);
    CHECK(shm.shm_perm.key == key && shm.shm_segsz == 4096 && shm.shm_cpid == getpid());
    CHECK(shm.shm_nattch == 2 && shm.shm_internal == NULL && shm.shm_atime > 0);
    shm.shm_perm.mode = 0640;
    CHECK(syscall(SYS_freebsd7_shmctl, h, IPC_SET, &shm) == 0);
    CHECK(shmctl(h, IPC_STAT, &current) == 0 && (current.shm_perm.mode & 0777) == 0640);
    CHECK(syscall(SYS_freebsd7_shmctl, -1, IPC_SET, NULL) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_freebsd7_shmctl, h, IPC_RMID, NULL) == 0);
#else
    CHECK(syscall(SYS_freebsd7_shmctl, h, IPC_STAT, NULL) == -1 && errno == ENOSYS);
    CHECK(shmctl(h, IPC_RMID, NULL) == 0);
#endif
    h = -1;
    CHECK(*b == 42 && shmdt(a) == 0 && shmdt(b) == 0);
    puts("ipcmux probe passed");
    return 0;
fail:
    if (s >= 0) semctl(s, 0, IPC_RMID);
    if (q >= 0) msgctl(q, IPC_RMID, NULL);
    if (h >= 0) shmctl(h, IPC_RMID, NULL);
    return 1;
}
