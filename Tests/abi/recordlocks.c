// FreeBSD struct flock is 32 bytes on both supported 64-bit ABIs.
#include <sys/types.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "recordlocks:%d %s, errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)

static int
lock(int fd, int op, int type, int whence, off_t offset, off_t length)
{
    struct flock fl = {.l_type = type, .l_whence = whence,
        .l_start = offset, .l_len = length};
    return fcntl(fd, op, &fl);
}

int main(void)
{
    _Static_assert(sizeof(struct flock) == 32, "flock layout");
    const char *file = "/tmp/recordlocks";
    int f = open(file, O_RDWR | O_CREAT | O_EXCL, 0600);
    int other = open(file, O_RDONLY);
    CHECK(f >= 0 && other >= 0 && ftruncate(f, 100) == 0);
    CHECK(lock(other, F_SETLK, F_WRLCK, SEEK_SET, 0, 0) == -1 && errno == EBADF);
    CHECK(lock(f, F_SETLK, F_WRLCK, SEEK_SET, -1, 1) == -1 && errno == EINVAL);
    CHECK(lock(f, F_SETLK, F_WRLCK, SEEK_END, -90, 30) == 0);
    CHECK(lseek(f, 30, SEEK_SET) == 30);
    CHECK(lock(f, F_SETLK, F_UNLCK, SEEK_CUR, 0, -10) == 0);
    struct flock q = {.l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = 10, .l_len = 1};
    CHECK(fcntl(f, F_GETLK, &q) == 0 && q.l_type == F_UNLCK);
    int p[2];
    CHECK(pipe(p) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        close(p[0]);
        q.l_type = F_RDLCK;
        CHECK(fcntl(f, F_GETLK, &q) == 0 && q.l_pid == getppid() &&
            q.l_start == 10 && q.l_len == 10 && q.l_type == F_WRLCK);
        CHECK(lock(f, F_SETLK, F_WRLCK, SEEK_SET, 20, 10) == 0);
        CHECK(lock(f, F_SETLK, F_RDLCK, SEEK_SET, 30, 1) == -1 && errno == EAGAIN);
        CHECK(write(p[1], "x", 1) == 1);
        alarm(5);
        CHECK(lock(f, F_SETLKW, F_WRLCK, SEEK_SET, 0, 0) == 0);
        _exit(0);
    }
    close(p[1]);
    char marker;
    CHECK(read(p[0], &marker, 1) == 1);
    CHECK(close(other) == 0); // any descriptor on that file releases parent locks
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(lock(f, F_SETLK, F_WRLCK, SEEK_SET, 0, 0) == 0);
    CHECK(close(f) == 0 && unlink(file) == 0);
    puts("recordlocks probe passed");
    return 0;
}
