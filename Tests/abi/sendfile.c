#include <sys/types.h>
#include <sys/socket.h>
#include <sys/mman.h>
#include <sys/uio.h>
#include <sys/wait.h>

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                               \
    if (!(test)) {                                                     \
        fprintf(stderr, "sendfile line %d failed (%s), errno %d\n",    \
            __LINE__, #test, errno);                                   \
        return 1;                                                      \
    }                                                                  \
} while (0)

static unsigned char payload[57337];

static int
expect(int fd, const void *data, size_t size)
{
    const unsigned char *p = data;
    unsigned char buf[1021];
    while (size) {
        ssize_t n = read(fd, buf, size < sizeof(buf) ? size : sizeof(buf));
        if (n <= 0 || memcmp(buf, p, n) != 0)
            return 0;
        p += n;
        size -= n;
    }
    return 1;
}

int
main(void)
{
    int s[2], status;
    off_t sent = -1;
    const char *path = "/tmp/sendfile-data";
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    int wo = open(path, O_WRONLY);
    CHECK(fd >= 0 && wo >= 0 && unlink(path) == 0);
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, s) == 0);
    CHECK(write(fd, "0123456789", 10) == 10 && lseek(fd, 7, SEEK_SET) == 7);
    struct iovec header[] = {{ "A", 1 }, { "BC", 2 }};
    struct iovec trailer[] = {{ "xy", 2 }, { "z", 1 }};
    struct sf_hdtr h = { header, 2, trailer, 2 };
    CHECK(sendfile(fd, s[0], 3, 4, &h, &sent, 0) == 0 && sent == 10);
    CHECK(expect(s[1], "ABC3456xyz", 10));
    CHECK(sendfile(fd, s[0], 8, 0, NULL, &sent, 0) == 0 && sent == 2);
    CHECK(expect(s[1], "89", 2));
    CHECK(sendfile(fd, s[0], 6, 20, NULL, NULL, 0) == 0);
    CHECK(expect(s[1], "6789", 4));
    CHECK(sendfile(fd, s[0], 100, 0, NULL, &sent, 0) == 0 && sent == 0);
    CHECK(lseek(fd, 0, SEEK_CUR) == 7);
    CHECK(sendfile(fd, s[0], -1, 1, NULL, NULL, 0) == -1 && errno == EINVAL);
    CHECK(sendfile(wo, s[0], 0, 1, NULL, NULL, 0) == -1 && errno == EBADF);
    CHECK(sendfile(fd, fd, 0, 1, NULL, NULL, 0) == -1 && errno == ENOTSOCK);
    CHECK(sendfile(s[0], s[1], 0, 1, NULL, NULL, 0) == -1 && errno == EINVAL);
    CHECK(sendfile(fd, -1, 0, 1, NULL, NULL, 0) == -1 && errno == EBADF);
    CHECK(close(wo) == 0);
    h.hdr_cnt = 1025;
    CHECK(sendfile(fd, s[0], 0, 1, &h, NULL, 0) == -1 && errno == EINVAL);
    h.hdr_cnt = 2;

    // Descriptor-backed shared memory can cross physical page boundaries.
    int shm = shm_open(SHM_ANON, O_RDWR | O_CREAT, 0600);
    CHECK(shm >= 0 && ftruncate(shm, 4101) == 0);
    CHECK(pwrite(shm, "cross-page", 10, 4091) == 10);
    CHECK(sendfile(shm, s[0], 4091, 0, NULL, &sent, 0) == 0 && sent == 10);
    CHECK(expect(s[1], "cross-page", 10) && close(shm) == 0);

    for (size_t i = 0; i < sizeof(payload); i++)
        payload[i] = (i * 23 + i / 251) & 255;
    CHECK(pwrite(fd, payload, sizeof(payload), 0) == sizeof(payload));

    // Neither queue size nor first partial count is fixed by the ABI.
    CHECK(fcntl(s[0], F_SETFL, O_NONBLOCK) == 0);
    size_t total = 0;
    for (;;) {
        sent = -1;
        int rc = sendfile(fd, s[0], 0, 0, NULL, &sent, 0);
        CHECK(sent >= 0 && sent <= sizeof(payload));
        total += sent;
        CHECK(total <= 16 * 1024 * 1024);
        if (rc == -1) {
            CHECK(errno == EAGAIN);
            break;
        }
        CHECK(rc == 0 && sent == sizeof(payload));
    }
    CHECK(total > 0);
    for (size_t n = 0; n < total; n += sizeof(payload))
        CHECK(expect(s[1], payload, total - n < sizeof(payload) ? total - n : sizeof(payload)));
    CHECK(fcntl(s[0], F_SETFL, 0) == 0);

    // Larger than the SwiftBSD socket ring. Retry after the reader
    // drains space without replaying the header or skipping any payload.
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        close(s[0]);
        char byte;
        _exit(expect(s[1], "ABC", 3) && expect(s[1], payload + 5, sizeof(payload) - 5) &&
            expect(s[1], "xyz", 3) && read(s[1], &byte, 1) == 0 ? 0 : 2);
    }
    CHECK(close(s[1]) == 0);
    CHECK(sendfile(fd, s[0], 5, 0, &h, &sent, 0) == 0 && sent == sizeof(payload) + 1);
    CHECK(close(s[0]) == 0 && close(fd) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("sendfile probe passed");
    return 0;
}
