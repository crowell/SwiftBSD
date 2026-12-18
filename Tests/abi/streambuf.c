// FreeBSD AF_LOCAL streams are flow-controlled by the receiver's byte queue.
#include <sys/types.h>
#include <sys/socket.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "streambuf line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)

static int
option(int fd, int which)
{
    int value;
    socklen_t n = sizeof(value);
    if (getsockopt(fd, SOL_SOCKET, which, &value, &n) < 0 || n != sizeof(value))
        return -1;
    return value;
}

int
main(void)
{
    static unsigned char input[49152], output[49152];
    int s[2], value = 32768;
    for (size_t i = 0; i < sizeof(input); ++i)
        input[i] = i % 251;
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM | SOCK_NONBLOCK, 0, s) == 0);
    int a = s[0], b = s[1], alias = dup(b);
    CHECK(alias >= 0);
    CHECK(setsockopt(alias, SOL_SOCKET, SO_RCVBUF, &value, sizeof(value)) == 0);
    CHECK(option(b, SO_RCVBUF) == value);
    value = 8192;
    CHECK(setsockopt(a, SOL_SOCKET, SO_SNDBUF, &value, sizeof(value)) == 0);
    CHECK(option(a, SO_SNDBUF) == 8192 && option(b, SO_RCVBUF) == 32768);
    CHECK(write(a, input, 32768) == 32768);
    CHECK(write(a, input, 1) == -1 && errno == EAGAIN);
    CHECK(read(b, output, 16384) == 16384);
    CHECK(write(a, input + 32768, 16384) == 16384);
    // Shrinking a live queue never discards data.
    CHECK(setsockopt(b, SOL_SOCKET, SO_RCVBUF, &value, sizeof(value)) == 0);
    struct pollfd pfd = { .fd = a, .events = POLLOUT };
    CHECK(poll(&pfd, 1, 0) == 0);
    CHECK(read(alias, output + 16384, 32768) == 32768);
    CHECK(memcmp(input, output, sizeof(input)) == 0);
    CHECK(poll(&pfd, 1, 0) == 1 && (pfd.revents & POLLOUT));
    value = 0;
    CHECK(setsockopt(a, SOL_SOCKET, SO_SNDBUF, &value, sizeof(value)) == -1 && errno == EINVAL);
    CHECK(option(a, SO_SNDBUF) == 8192);
    CHECK(close(a) == 0 && close(b) == 0 && close(alias) == 0);
    puts("streambuf probe passed");
    return 0;
}
