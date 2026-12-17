// FreeBSD guest ABI probe for positioned vectors and file storage.
#include <sys/stat.h>
#include <sys/uio.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "fileops line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    int fd = open("/tmp/vectors", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0);
    int reader = open("/tmp/vectors", O_RDONLY);
    CHECK(reader >= 0 && unlink("/tmp/vectors") == 0);
    CHECK(posix_fallocate(reader, 0, 1) == EBADF);
    CHECK(posix_fallocate(fd, -1, 1) == EINVAL);
    CHECK(posix_fallocate(fd, 1, 0) == EINVAL);
    CHECK(posix_fallocate(fd, 2, 10) == 0);
    CHECK(posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL) == 0);
    CHECK(posix_fadvise(reader, 0, 0, 123) == EINVAL);
    CHECK(posix_fadvise(-1, 0, 0, POSIX_FADV_NORMAL) == EBADF);

    struct iovec out[] = { { "ABC", 3 }, { NULL, 0 }, { "def", 3 } };
    CHECK(lseek(fd, 4, SEEK_SET) == 4);
    CHECK(pwritev(fd, out, 3, 2) == 6);
    CHECK(lseek(fd, 0, SEEK_CUR) == 4);
    CHECK(pwritev(reader, out, 3, 0) == -1 && errno == EBADF);
    CHECK(posix_fallocate(fd, 0, 1) == 0);
    struct stat st;
    CHECK(fstat(fd, &st) == 0 && st.st_size == 12);

    char a[5], b[10];
    struct iovec in[] = { { a, sizeof(a) }, { b, sizeof(b) } };
    CHECK(preadv(reader, in, 2, 0) == 12);
    CHECK(memcmp(a, "\0\0ABC", 5) == 0 && memcmp(b, "def\0\0\0\0", 7) == 0);
    CHECK(lseek(reader, 0, SEEK_CUR) == 0);
    CHECK(preadv(reader, in, 2, -1) == -1 && errno == EINVAL);
    CHECK(readv(reader, in, 2) == 12 && lseek(reader, 0, SEEK_CUR) == 12);
    CHECK(fcntl(fd, F_SETFL, O_APPEND) == 0);
    CHECK(pwritev(fd, out, 3, 0) == 6 && lseek(fd, 0, SEEK_CUR) == 4);
    CHECK(preadv(fd, in, 2, 12) == 6 && memcmp(a, "ABCde", 5) == 0 && b[0] == 'f');

    struct spacectl_range range = { .r_offset = 3, .r_len = 4 }, remaining;
    CHECK(fspacectl(fd, SPACECTL_DEALLOC, &range, 0, &remaining) == 0);
    CHECK(remaining.r_len == 0 && fstat(fd, &st) == 0 && st.st_size == 18);
    CHECK(pread(fd, b, 6, 2) == 6 && memcmp(b, "A\0\0\0\0f", 6) == 0);
    CHECK(fdatasync(fd) == 0);
    CHECK(close(reader) == 0 && close(fd) == 0);

    int channels[2];
    CHECK(pipe(channels) == 0);
    CHECK(preadv(channels[0], in, 2, 0) == -1 && errno == ESPIPE);
    CHECK(pwritev(channels[1], out, 3, 0) == -1 && errno == ESPIPE);
    CHECK(posix_fadvise(channels[0], 0, 0, POSIX_FADV_RANDOM) == ESPIPE);
    CHECK(posix_fallocate(channels[1], 0, 8) == ESPIPE);
    CHECK(close(channels[0]) == 0 && close(channels[1]) == 0);
    puts("fileops probe passed");
    return 0;
}
