#include <sys/types.h>
#include <sys/stat.h>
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
    CHECK(close(in) == 0 && close(out) == 0 && close(append) == 0);
    puts("copyrange probe passed");
    return 0;
}
