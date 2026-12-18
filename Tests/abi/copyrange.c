#include <sys/types.h>
#include <sys/stat.h>
#include <sys/resource.h>
#include <sys/uio.h>
#include <signal.h>
#include <aio.h>
#include <time.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "copyrange line %d failed (%s), errno %d\n",    \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static volatile sig_atomic_t exceeded;

static void
on_limit(int signo)
{
    if (signo == SIGXFSZ)
        ++exceeded;
}

int
main(void)
{
    const char *src = "/tmp/copy-in", *dst = "/tmp/copy-out";
    int in = open(src, O_CREAT | O_EXCL | O_RDWR, 0600);
    int out = open(dst, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(in >= 0 && out >= 0);
    int append = open(dst, O_WRONLY | O_APPEND);
    CHECK(append >= 0 && unlink(src) == 0 && unlink(dst) == 0);
    CHECK(write(in, "abcdefghij", 10) == 10);
    CHECK(lseek(in, 2, SEEK_SET) == 2);
    CHECK(copy_file_range(in, NULL, out, NULL, 3, 0) == 3);
    CHECK(lseek(in, 0, SEEK_CUR) == 5 && lseek(out, 0, SEEK_CUR) == 3);

    off_t from = 8, to = 5;
    CHECK(copy_file_range(in, &from, out, &to, 20, 0) == 2);
    CHECK(from == 10 && to == 7);
    CHECK(copy_file_range(in, &from, out, &to, 1, 0) == 0);
    CHECK(from == 10 && to == 7);
    CHECK(lseek(in, 0, SEEK_CUR) == 5 && lseek(out, 0, SEEK_CUR) == 3);
    char buf[16];
    CHECK(pread(out, buf, sizeof(buf), 0) == 7 && memcmp(buf, "cde\0\0ij", 7) == 0);

    from = 0;
    to = 1;
    CHECK(copy_file_range(in, &from, in, &to, 4, 0) == -1 && errno == EINVAL);
    CHECK(from == 0 && to == 1);
    to = 7;
    CHECK(copy_file_range(in, &from, in, &to, 3, 0) == 3);
    CHECK(from == 3 && to == 10);
    CHECK(pread(in, buf, sizeof(buf), 0) == 10 && memcmp(buf, "abcdefgabc", 10) == 0);
    CHECK(copy_file_range(in, NULL, append, NULL, 1, 0) == -1 && errno == EBADF);
    CHECK(copy_file_range(in, NULL, out, NULL, 1, 1) == -1 && errno == EINVAL);
    from = -1;
    CHECK(copy_file_range(in, &from, out, NULL, 1, 0) == -1 && errno == EINVAL);
    CHECK(lseek(out, 0, SEEK_CUR) == 3);
    struct rlimit limit;
    CHECK(getrlimit(RLIMIT_FSIZE, &limit) == 0);
    CHECK(signal(SIGXFSZ, on_limit) != SIG_ERR);
    limit.rlim_cur = 5;
    CHECK(setrlimit(RLIMIT_FSIZE, &limit) == 0);
    CHECK(ftruncate(out, 0) == 0 && lseek(out, 0, SEEK_SET) == 0);
    struct iovec vec[] = {{.iov_base = "abc", .iov_len = 3},
                          {.iov_base = "def", .iov_len = 3}};
    CHECK(writev(out, vec, 2) == 5 && exceeded == 0);
    CHECK(lseek(out, 0, SEEK_CUR) == 5);
    CHECK(write(out, "z", 0) == 0 && exceeded == 0);
    CHECK(write(out, "x", 1) == -1 && errno == EFBIG && exceeded == 1);
    CHECK(pwrite(out, "xy", 2, 4) == 1 && exceeded == 1);
    CHECK(pwritev(out, vec, 2, 2) == 3 && exceeded == 1);
    CHECK(lseek(out, 0, SEEK_CUR) == 5);
    CHECK(pread(out, buf, sizeof(buf), 0) == 5 && memcmp(buf, "ababc", 5) == 0);
    CHECK(write(append, "x", 1) == -1 && errno == EFBIG && exceeded == 2);
    CHECK(ftruncate(out, 6) == -1 && errno == EFBIG && exceeded == 3);
    from = 0;
    to = 3;
    CHECK(copy_file_range(in, &from, out, &to, 4, 0) == 2 && exceeded == 3);
    CHECK(from == 2 && to == 5);
    CHECK(copy_file_range(in, &from, out, &to, 1, 0) == -1 && errno == EFBIG && exceeded == 4);
    CHECK(from == 2 && to == 5);
    CHECK(posix_fallocate(out, 0, 7) == EFBIG && exceeded == 5);
    char input[] = "xyz";
    struct aiocb cb = {.aio_fildes = out, .aio_buf = input, .aio_nbytes = 3,
        .aio_offset = 5, .aio_sigevent.sigev_notify = SIGEV_NONE};
    const struct aiocb *jobs[] = {&cb};
    struct timespec timeout = {2, 0};
    CHECK(aio_write(&cb) == 0 && aio_suspend(jobs, 1, &timeout) == 0);
    CHECK(aio_error(&cb) == 0 && aio_return(&cb) == 3 && exceeded == 5);
    CHECK(close(in) == 0 && close(out) == 0 && close(append) == 0);
    puts("copyrange probe passed");
    return 0;
}
