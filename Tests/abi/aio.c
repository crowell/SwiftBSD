// FreeBSD native AIO. A submission can race its completion or cancellation.
#include <sys/types.h>
#include <sys/uio.h>
#include <aio.h>
#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

_Static_assert(sizeof(struct aiocb) == 160, "FreeBSD LP64 aiocb");
_Static_assert(offsetof(struct aiocb, aio_offset) == 8, "aio_offset");
_Static_assert(offsetof(struct aiocb, aio_lio_opcode) == 48, "aio_lio_opcode");
_Static_assert(offsetof(struct aiocb, aio_sigevent) == 80, "aio_sigevent");

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "aio line %d failed (%s), errno %d\n",           \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static int
finished(struct aiocb *cb)
{
    const struct aiocb *list[] = {NULL, cb};
    struct timespec timeout = {2, 0};
    return (aio_suspend(list, 2, &timeout) == 0 && aio_error(cb) == 0);
}

int
main(void)
{
    int fd = open("/tmp/aioprobe", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && unlink("/tmp/aioprobe") == 0);
    char input[] = "abcdef", output[8] = {0};
    struct aiocb cb = {.aio_fildes = fd, .aio_buf = input, .aio_nbytes = 6,
        .aio_sigevent.sigev_notify = SIGEV_NONE};
    CHECK(aio_write(&cb) == 0);
    int state = aio_error(&cb);
    CHECK(state == EINPROGRESS || state == 0);
    CHECK(finished(&cb) && aio_return(&cb) == 6);
    CHECK(aio_return(&cb) == -1 && errno == EINVAL);
    CHECK(lseek(fd, 0, SEEK_CUR) == 0);

    cb.aio_buf = output;
    cb.aio_offset = 2;
    CHECK(aio_read(&cb) == 0);
    struct aiocb *done = NULL;
    struct timespec timeout = {2, 0}, zero = {0, 0};
    CHECK(aio_waitcomplete(&done, &timeout) == 4 && done == &cb);
    CHECK(memcmp(output, "cdef", 4) == 0);
    CHECK(aio_waitcomplete(&done, &zero) == -1 && errno == EAGAIN && done == NULL);
    CHECK(aio_fsync(O_SYNC, &cb) == 0 && finished(&cb) && aio_return(&cb) == 0);

    struct iovec vec[] = {{input + 3, 3}, {input, 3}};
    cb.aio_offset = 0;
    cb.aio_iov = vec;
    cb.aio_iovcnt = 2;
    CHECK(aio_writev(&cb) == 0 && finished(&cb) && aio_return(&cb) == 6);
    vec[0].iov_base = output;
    vec[1].iov_base = output + 3;
    CHECK(aio_readv(&cb) == 0 && finished(&cb) && aio_return(&cb) == 6);
    CHECK(memcmp(output, "defabc", 6) == 0);

    struct aiocb first = {.aio_fildes = fd, .aio_buf = output, .aio_nbytes = 3,
        .aio_offset = 3, .aio_lio_opcode = LIO_READ, .aio_sigevent.sigev_notify = SIGEV_NONE};
    struct aiocb second = first;
    second.aio_buf = output + 3;
    second.aio_offset = 0;
    struct aiocb *jobs[] = {&first, NULL, &second};
    CHECK(lio_listio(LIO_WAIT, jobs, 3, NULL) == 0);
    CHECK(aio_error(&first) == 0 && aio_return(&first) == 3);
    CHECK(aio_error(&second) == 0 && aio_return(&second) == 3);
    CHECK(memcmp(output, "abcdef", 6) == 0);
    CHECK(aio_cancel(fd, NULL) == AIO_ALLDONE);

    CHECK(aio_read(&first) == 0);
    int canceled = aio_cancel(fd, &first);
    if (canceled == AIO_CANCELED) {
        CHECK(aio_error(&first) == ECANCELED);
        CHECK(aio_return(&first) == -1 && errno == ECANCELED);
    } else {
        CHECK(canceled == AIO_NOTCANCELED || canceled == AIO_ALLDONE);
        CHECK(finished(&first) && aio_return(&first) == 3);
    }
    CHECK(close(fd) == 0);
    puts("aio probe passed");
    return 0;
}
