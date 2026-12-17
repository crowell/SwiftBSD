// FreeBSD 15.2 System V semaphore sets, not the POSIX ksem API.
#define _WANT_SEMUN
#include <sys/types.h>
#include <sys/ipc.h>
#include <sys/sem.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(expr) do {                                                \
    errno = 0;                                                          \
    if (!(expr)) {                                                      \
        fprintf(stderr, "sysvsem line %d failed (%s), errno %d\n",      \
            __LINE__, #expr, errno);                                    \
        goto fail;                                                      \
    }                                                                   \
} while (0)

static int
waiting(int id, int which)
{
    for (int n = 0; n < 500; n++) {
        int count = semctl(id, 0, which);
        if (count != 0)
            return count;
        usleep(5000);
    }
    return 0;
}

int
main(void)
{
    key_t key = (arc4random() & 0x3fffffff) | 0x40000000;
    int id = -1, status;
    pid_t parent = getpid(), child;
    unsigned short values[2] = { 2, 0 };
    union semun array = { .array = values };
    struct semid_ds info;
    union semun buf = { .buf = &info };
    struct sembuf vector[] = { {0, -2, 0}, {1, -1, IPC_NOWAIT} };
    struct sembuf op = {1, 1, 0};
    CHECK(semget(IPC_PRIVATE, 0, 0600) == -1 && errno == EINVAL);
    id = semget(key, 2, IPC_CREAT | IPC_EXCL | 0600);
    CHECK(id >= 0 && semget(key, 0, 0600) == id);
    CHECK(semget(key, 3, 0600) == -1 && errno == EINVAL);
    CHECK(semget(key, 1, IPC_CREAT | IPC_EXCL) == -1 && errno == EEXIST);
    CHECK(semctl(id, 0, IPC_STAT, buf) == 0 && info.sem_nsems == 2);
    CHECK(info.sem_perm.key == key && info.sem_perm.uid == geteuid());
    CHECK(info.sem_otime == 0 && info.sem_ctime != 0);
    info.sem_perm.mode = 0640;
    CHECK(semctl(id, 0, IPC_SET, buf) == 0);
    CHECK(semctl(id, 0, IPC_STAT, buf) == 0 && (info.sem_perm.mode & 0777) == 0640);
    CHECK(semctl(id, 0, SETALL, array) == 0);
    CHECK(semop(id, vector, 2) == -1 && errno == EAGAIN);
    values[0] = values[1] = 99;
    CHECK(semctl(id, 0, GETALL, array) == 0 && values[0] == 2 && values[1] == 0);
#ifdef __amd64__
    // GENERIC amd64 retains COMPAT_FREEBSD7. GENERIC arm64 does not.
    CHECK(syscall(SYS_semsys, 0, id, 0, GETVAL, 0) == 2);
    CHECK(syscall(SYS_freebsd7___semctl, id, 0, GETVAL, 0) == 2);
#endif
    CHECK(semop(id, &op, 1) == 0 && semop(id, vector, 2) == 0);
    CHECK(semctl(id, 1, GETPID) == parent && semctl(id, 0, GETVAL) == 0);
    CHECK(semctl(id, 0, IPC_STAT, buf) == 0 && info.sem_otime != 0);
    CHECK(semctl(id, 0, SETVAL, (union semun){ .val = 32768 }) == -1 && errno == ERANGE);
    op.sem_num = 2;
    CHECK(semop(id, &op, 1) == -1 && errno == EFBIG);
    CHECK(semop(id, &op, 101) == -1 && errno == E2BIG);

    // The child undoes a decrement at exit. The parent observes a real
    // waiter count before waking it. The child can use its inherited group
    // for read access after setuid, but cannot alter or remove the set.
    child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        op = (struct sembuf){0, -1, SEM_UNDO};
        CHECK(semop(id, &op, 1) == 0);
        if (geteuid() == 0) {
            CHECK(setuid(1001) == 0);
            CHECK(semctl(id, 0, GETVAL) == 0);
            CHECK(semop(id, &op, 1) == -1 && errno == EACCES);
            CHECK(semctl(id, 0, IPC_RMID) == -1 && errno == EACCES);
        }
        _exit(0);
    }
    CHECK(waiting(id, GETNCNT) == 1);
    CHECK(semctl(id, 0, SETVAL, (union semun){ .val = 1 }) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(semctl(id, 0, GETVAL) == 1 && semctl(id, 0, GETNCNT) == 0);
    child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        op = (struct sembuf){0, 0, 0};
        CHECK(semop(id, &op, 1) == -1 && errno == EIDRM);
        _exit(0);
    }
    CHECK(waiting(id, GETZCNT) == 1);
    CHECK(semctl(id, 0, IPC_RMID) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(semctl(id, 0, GETVAL) == -1 && errno == EINVAL);
    CHECK(semget(key, 0, 0) == -1 && errno == ENOENT);
    puts("sysvsem probe passed");
    return 0;
fail:
    if (id >= 0 && getpid() == parent)
        semctl(id, 0, IPC_RMID);
    return 1;
}
