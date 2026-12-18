// FreeBSD AF_LOCAL streams are flow-controlled by the receiver's byte queue.
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <time.h>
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
    // The default high-water marks should agree with the socket options
    // even when kernels have different amounts of buffer space.
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, s) == 0);
    unsigned long space;
    size_t len = sizeof(space);
    CHECK(sysctlbyname("net.local.stream.sendspace", &space, &len, NULL, 0) == 0);
    CHECK(len == sizeof(space) && space == option(s[0], SO_SNDBUF));
    CHECK(sysctlbyname("net.local.stream.recvspace", &space, &len, NULL, 0) == 0);
    CHECK(len == sizeof(space) && space == option(s[0], SO_RCVBUF));

    alias = dup(s[0]);
    CHECK(alias >= 0);
    struct timeval tv = { .tv_usec = 10000 };
    CHECK(setsockopt(alias, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) == 0);
    tv.tv_usec = 1000000;
    CHECK(setsockopt(alias, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv)) == -1 && errno == EDOM);
    CHECK(setsockopt(alias, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv) - 1) == -1 && errno == EINVAL);
    socklen_t n = sizeof(tv);
    CHECK(getsockopt(s[0], SOL_SOCKET, SO_RCVTIMEO, &tv, &n) == 0);
    CHECK(n == sizeof(tv) && tv.tv_sec == 0 && tv.tv_usec == 10000);
    CHECK(getsockopt(s[0], SOL_SOCKET, SO_SNDTIMEO, &tv, &n) == 0);
    CHECK(n == sizeof(tv) && tv.tv_sec == 0 && tv.tv_usec == 0);

    struct timespec start, end;
    CHECK(clock_gettime(CLOCK_MONOTONIC_PRECISE, &start) == 0);
    CHECK(recv(s[0], output, 1, 0) == -1 && errno == EAGAIN);
    CHECK(clock_gettime(CLOCK_MONOTONIC_PRECISE, &end) == 0);
    CHECK((end.tv_sec - start.tv_sec) * 1000000000 + end.tv_nsec - start.tv_nsec >= 10000000);
    CHECK(write(s[1], input, 1) == 1 && read(alias, output, 1) == 1);
    CHECK(close(s[0]) == 0 && close(s[1]) == 0 && close(alias) == 0);
    puts("streambuf probe passed");
    return 0;
}
