#include <sys/shm.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "sysvshm line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)

int main(void) {
    const key_t key = 0x1234567887654321L;
    const size_t size = 8193;
    struct shmid_ds ds;
    _Static_assert(sizeof(ds) == 80, "shmid_ds");
    CHECK(shmget(IPC_PRIVATE, 0, 0600) == -1 && errno == EINVAL);
    CHECK(shmget(key, size, 0600) == -1 && errno == ENOENT);
    int id = shmget(key, size, IPC_CREAT | IPC_EXCL | 0600);
    CHECK(id != -1 && shmget(key, 0, 0) == id);
    CHECK(shmget(key, size, IPC_CREAT | IPC_EXCL) == -1 && errno == EEXIST);
    CHECK(shmget(key, size + 4096, 0) == -1 && errno == EINVAL);
    CHECK(shmctl(id, IPC_STAT, &ds) == 0 && ds.shm_segsz == 12288);
    CHECK(ds.shm_perm.key == key && ds.shm_perm.uid == geteuid());
    CHECK(ds.shm_nattch == 0 && ds.shm_cpid == getpid());
    ds.shm_perm.mode = 0640;
    CHECK(shmctl(id, IPC_SET, &ds) == 0);
    CHECK(shmctl(id, IPC_STAT, &ds) == 0 && (ds.shm_perm.mode & 0777) == 0640);
    CHECK(shmat(id, (void *)1, 0) == (void *)-1 && errno == EINVAL);
    unsigned char *p = shmat(id, NULL, 0);
    CHECK(p != (void *)-1 && p[0] == 0 && p[8192] == 0);
    p[8192] = 42;
    unsigned char *q = shmat(id, NULL, SHM_RDONLY);
    CHECK(q != (void *)-1 && q != p && q[8192] == 42);
    CHECK(mprotect(q, 4096, PROT_READ | PROT_WRITE) == -1);
    CHECK(shmctl(id, IPC_STAT, &ds) == 0 && ds.shm_nattch == 2 && ds.shm_lpid == getpid());
    CHECK(shmdt(q + 4096) == -1 && errno == EINVAL);
    CHECK(shmdt(q) == 0);
    CHECK(shmctl(id, IPC_RMID, NULL) == 0);
    CHECK(shmget(key, 1, 0600) == -1 && errno == ENOENT);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        if (shmctl(id, IPC_STAT, &ds) != 0 || ds.shm_nattch != 2) _exit(2);
        if (p[8192] != 42) _exit(3);
        if (mprotect(p, 4096, PROT_NONE) != 0 ||
            mprotect(p, 4096, PROT_READ | PROT_WRITE) != 0) _exit(4);
        p[0] = 73;
        p[8192] = 13;
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(p[0] == 73 && p[8192] == 13);
    CHECK(shmctl(id, IPC_STAT, &ds) == 0 && ds.shm_nattch == 1);
    CHECK(shmdt(p) == 0);
    CHECK(shmctl(id, IPC_STAT, &ds) == -1 && errno == EINVAL);
    int other = shmget(IPC_PRIVATE, size, 0600);
    CHECK(other != -1 && other != id);
    CHECK(shmat(id, NULL, 0) == (void *)-1 && errno == EINVAL);
    q = shmat(other, p + 1, SHM_RND);
    CHECK(q == p && q[0] == 0 && q[8192] == 0);
    CHECK(shmdt(q) == 0);
    CHECK(shmctl(other, IPC_RMID, NULL) == 0);
    puts("sysvshm probe passed");
    return 0;
}
