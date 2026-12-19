// Unmodified FreeBSD lio_listio on a mounted native UFS root. The first
// list has two independent positioned writes; the second checks same-inode
// fallback. A separate cold stock-FreeBSD boot runs "verify" after SwiftBSD.
#include <sys/types.h>
#include <aio.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                     \
    if (!(test)) {                                                           \
        fprintf(stderr, "native AIO line %d failed (%s), errno %d\n",       \
            __LINE__, #test, errno);                                         \
        return 1;                                                            \
    }                                                                        \
} while (0)

static unsigned char zero[1024];
static unsigned char a[512], b[512], found[1024];

static int
verify(void)
{
    int left = open("pair-left", O_RDONLY);
    int right = open("pair-right", O_RDONLY);
    int fallback = open("pair-fallback", O_RDONLY);
    CHECK(left >= 0 && right >= 0 && fallback >= 0);
    CHECK(pread(left, found, 512, 0) == 512 && memcmp(found, a, 512) == 0);
    CHECK(pread(right, found, 512, 0) == 512 && memcmp(found, b, 512) == 0);
    CHECK(pread(fallback, found, 1024, 0) == 1024);
    CHECK(memcmp(found, a, 512) == 0 && memcmp(found + 512, b, 512) == 0);
    CHECK(close(left) == 0 && close(right) == 0 && close(fallback) == 0);
    puts("Native UFS AIO pair passed");
    return 0;
}

static int
pair(void)
{
    int left = open("pair-left", O_CREAT | O_TRUNC | O_RDWR, 0600);
    int right = open("pair-right", O_CREAT | O_TRUNC | O_RDWR, 0600);
    int fallback = open("pair-fallback", O_CREAT | O_TRUNC | O_RDWR, 0600);
    CHECK(left >= 0 && right >= 0 && fallback >= 0);
    CHECK(write(left, zero, 512) == 512 && write(right, zero, 512) == 512);
    CHECK(write(fallback, zero, 1024) == 1024);

    struct aiocb first = {.aio_fildes = left, .aio_buf = a, .aio_nbytes = 512,
        .aio_offset = 0, .aio_lio_opcode = LIO_WRITE,
        .aio_sigevent.sigev_notify = SIGEV_NONE};
    struct aiocb second = {.aio_fildes = right, .aio_buf = b, .aio_nbytes = 512,
        .aio_offset = 0, .aio_lio_opcode = LIO_WRITE,
        .aio_sigevent.sigev_notify = SIGEV_NONE};
    struct aiocb *jobs[] = {&first, &second};
    CHECK(lio_listio(LIO_WAIT, jobs, 2, NULL) == 0);
    CHECK(aio_error(&first) == 0 && aio_return(&first) == 512);
    CHECK(aio_error(&second) == 0 && aio_return(&second) == 512);
    CHECK(lseek(left, 0, SEEK_CUR) == 512 && lseek(right, 0, SEEK_CUR) == 512);
    CHECK(fsync(left) == 0 && fsync(right) == 0);

    first.aio_fildes = fallback;
    second.aio_fildes = fallback;
    second.aio_offset = 512;
    CHECK(lio_listio(LIO_WAIT, jobs, 2, NULL) == 0);
    CHECK(aio_error(&first) == 0 && aio_return(&first) == 512);
    CHECK(aio_error(&second) == 0 && aio_return(&second) == 512);
    CHECK(fsync(fallback) == 0);
    CHECK(lseek(fallback, 0, SEEK_CUR) == 1024);
    CHECK(close(left) == 0 && close(right) == 0 && close(fallback) == 0);
    return verify();
}

int
main(int argc, char **argv)
{
    for (size_t i = 0; i < sizeof(a); ++i) {
        a[i] = 0xa5;
        b[i] = 0x5a;
    }
    return argc > 1 && strcmp(argv[1], "verify") == 0 ? verify() : pair();
}
