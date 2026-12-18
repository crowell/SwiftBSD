// FreeBSD 15.2 unix(4) terminates SOCK_SEQPACKET records at MSG_EOR.
// A short receive retains the tail, unlike the SOCK_DGRAM protocol.
#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/wait.h>

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                               \
    if (!(test)) {                                                     \
        fprintf(stderr, "seqpacket line %d failed (%s), errno %d\n",   \
            __LINE__, #test, errno);                                   \
        return 1;                                                      \
    }                                                                  \
} while (0)

// LOCAL/DGRAM delimits each send, including zero-byte datagrams.
// A short receive discards the rest of that datagram, unlike SEQPACKET.
static int
datagrams(void)
{
    int s[2], value;
    socklen_t len = sizeof(value);
    char buf[8193] = {0};
    struct sockaddr addr;
    CHECK(socketpair(AF_INET, SOCK_DGRAM, 0, s) == -1 && errno == EOPNOTSUPP);
    CHECK(socketpair(AF_INET6, SOCK_STREAM, 0, s) == -1 && errno == EOPNOTSUPP);
    CHECK(socketpair(AF_LOCAL, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 6, s) == 0);
    CHECK(fcntl(s[0], F_GETFD) & FD_CLOEXEC);
    CHECK(fcntl(s[1], F_GETFL) & O_NONBLOCK);
    CHECK(getsockopt(s[0], SOL_SOCKET, SO_TYPE, &value, &len) == 0 && value == SOCK_DGRAM);
    CHECK(getsockopt(s[0], SOL_SOCKET, SO_DOMAIN, &value, &len) == 0 && value == AF_LOCAL);
    CHECK(getsockopt(s[0], SOL_SOCKET, SO_PROTOCOL, &value, &len) == 0 && value == 0);
    len = sizeof(addr);
    CHECK(getpeername(s[0], &addr, &len) == 0 && len == sizeof(addr));
    CHECK(addr.sa_family == AF_LOCAL && addr.sa_len == sizeof(addr));
    CHECK(getsockname(s[1], &addr, &len) == 0 && len == sizeof(addr));
    CHECK(recv(s[1], buf, sizeof(buf), 0) == -1 && errno == EAGAIN);

    struct iovec out[] = {{"foo", 3}, {"bar", 3}};
    struct msghdr sendhdr = {.msg_iov = out, .msg_iovlen = 2};
    CHECK(sendmsg(s[0], &sendhdr, 0) == 6);
    CHECK(write(s[0], "abc", 3) == 3);
    CHECK(ioctl(s[1], FIONREAD, &value) == 0 && value == 9);
    struct iovec v[] = {{buf, 2}, {buf + 2, 2}};
    struct msghdr msg = {.msg_iov = v, .msg_iovlen = 2, .msg_name = &addr, .msg_namelen = sizeof(addr)};
    CHECK(recvmsg(s[1], &msg, MSG_PEEK) == 4 && !memcmp(buf, "foob", 4));
    CHECK(msg.msg_namelen == sizeof(addr) && addr.sa_family == AF_LOCAL);
    CHECK((msg.msg_flags & (MSG_PEEK | MSG_TRUNC | MSG_EOR)) == (MSG_PEEK | MSG_TRUNC));
    CHECK(recvmsg(s[1], &msg, MSG_TRUNC) == 6 && !memcmp(buf, "foob", 4));
    CHECK(msg.msg_flags & MSG_TRUNC);
    CHECK(readv(s[1], v, 2) == 3 && !memcmp(buf, "abc", 3));
    CHECK(writev(s[1], out, 2) == 6);
    CHECK(recvfrom(s[0], buf, 1, MSG_TRUNC, &addr, &len) == 6 && buf[0] == 'f');
    CHECK(len == sizeof(addr) && addr.sa_family == AF_LOCAL);
    CHECK(read(s[0], buf, sizeof(buf)) == -1 && errno == EAGAIN);

    struct pollfd p = {.fd = s[0], .events = POLLIN};
    CHECK(write(s[1], "", 0) == 0);
    CHECK(poll(&p, 1, 0) == 1 && (p.revents & POLLIN));
    CHECK(read(s[0], buf, 1) == 0 && poll(&p, 1, 0) == 0);
    CHECK(write(s[1], buf, 8193) == -1 && errno == EMSGSIZE);
    CHECK(write(s[1], buf, 8192) == 8192);
    CHECK(write(s[1], buf, 8192) == -1 && errno == ENOBUFS);
    CHECK(close(s[1]) == 0);
    CHECK(getpeername(s[0], &addr, &len) == -1 && errno == ENOTCONN);
    CHECK(read(s[0], buf, 2) == 2);
    CHECK(read(s[0], buf, 2) == -1 && errno == ECONNRESET);
    CHECK(read(s[0], buf, 2) == -1 && errno == EAGAIN);
    CHECK(write(s[0], buf, 1) == -1 && errno == EDESTADDRREQ);
    CHECK(close(s[0]) == 0);
    return 0;
}

int
main(void)
{
    CHECK(datagrams() == 0);
    int s[2], type, count, status;
    socklen_t len = sizeof(type);
    char buf[64];
    CHECK(socketpair(AF_LOCAL, SOCK_SEQPACKET | SOCK_CLOEXEC, 0, s) == 0);
    CHECK(getsockopt(s[0], SOL_SOCKET, SO_TYPE, &type, &len) == 0 && type == SOCK_SEQPACKET);
    CHECK(fcntl(s[0], F_GETFD) & FD_CLOEXEC);
    CHECK(recv(s[1], buf, sizeof(buf), MSG_DONTWAIT) == -1 && errno == EAGAIN);

    CHECK(write(s[0], "ab", 2) == 2);
    CHECK(send(s[0], "c", 1, 0) == 1);
    CHECK(send(s[0], "de", 2, MSG_EOR) == 2);
    CHECK(send(s[0], "xyz", 3, MSG_EOR) == 3);
    CHECK(ioctl(s[1], FIONREAD, &count) == 0 && count == 8);
    struct iovec v[2] = {{buf, 1}, {buf + 1, sizeof(buf) - 1}};
    struct msghdr msg = {.msg_iov = v, .msg_iovlen = 2};
    CHECK(recvmsg(s[1], &msg, MSG_PEEK) == 5 && !memcmp(buf, "abcde", 5));
    CHECK((msg.msg_flags & (MSG_EOR | MSG_PEEK)) == (MSG_EOR | MSG_PEEK));
    v[1].iov_len = 1;
    CHECK(recvmsg(s[1], &msg, 0) == 2 && !memcmp(buf, "ab", 2));
    CHECK(!(msg.msg_flags & (MSG_TRUNC | MSG_EOR)));
    v[1].iov_len = sizeof(buf) - 1;
    CHECK(recvmsg(s[1], &msg, 0) == 3 && !memcmp(buf, "cde", 3));
    CHECK(msg.msg_flags & MSG_EOR);
    CHECK(read(s[1], buf, sizeof(buf)) == 3 && !memcmp(buf, "xyz", 3));

    struct iovec out[] = {{"hello", 5}, {" world", 6}};
    struct msghdr reply = {.msg_iov = out, .msg_iovlen = 2};
    CHECK(sendmsg(s[1], &reply, MSG_EOR) == 11);
    CHECK(sendmsg(s[1], &reply, MSG_EOR) == 11);
    CHECK(recv(s[0], buf, 2, MSG_TRUNC) == 2 && !memcmp(buf, "he", 2));
    CHECK(readv(s[0], v, 2) == 9 && !memcmp(buf, "llo world", 9));
    CHECK(recv(s[0], buf, sizeof(buf), 0) == 11 && !memcmp(buf, "hello world", 11));

    // MSG_WAITALL waits for the delayed continuation, but must stop
    // at the record boundary even though our iovecs have room to spare.
    CHECK(send(s[0], "first", 5, 0) == 5);
    pid_t continuation = fork();
    CHECK(continuation >= 0);
    if (continuation == 0) {
        CHECK(close(s[1]) == 0);
        CHECK(usleep(30000) == 0);
        CHECK(send(s[0], "second", 6, MSG_EOR) == 6);
        CHECK(send(s[0], "third", 5, MSG_EOR) == 5);
        _exit(0);
    }
    CHECK(recvmsg(s[1], &msg, MSG_WAITALL) == 11 && !memcmp(buf, "firstsecond", 11));
    CHECK(msg.msg_flags & MSG_EOR);
    CHECK(recv(s[1], buf, sizeof(buf), MSG_WAITALL) == 5 && !memcmp(buf, "third", 5));
    CHECK(waitpid(continuation, &status, 0) == continuation && WIFEXITED(status) && WEXITSTATUS(status) == 0);

    // pkg_script_run polls a nonblocking endpoint while a forked script
    // writes its output to the other endpoint. Drain data before EOF.
    CHECK(fcntl(s[0], F_SETFL, O_NONBLOCK) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(close(s[0]) == 0);
        CHECK(write(s[1], "script", 6) == 6);
        CHECK(close(s[1]) == 0);
        _exit(0);
    }
    CHECK(close(s[1]) == 0);
    struct pollfd p = {.fd = s[0], .events = POLLIN};
    CHECK(poll(&p, 1, 3000) == 1 && (p.revents & POLLIN));
    CHECK(read(s[0], buf, sizeof(buf)) == 6 && !memcmp(buf, "script", 6));
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(read(s[0], buf, sizeof(buf)) == 0);
    CHECK(send(s[0], "x", 1, MSG_NOSIGNAL) == -1 && errno == EPIPE);
    CHECK(close(s[0]) == 0);
    puts("seqpacket probe passed");
    return 0;
}
