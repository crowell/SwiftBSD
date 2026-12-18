// A TCP listener and a peer on the guest loopback interface. No host service.
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/uio.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "nosignal line %d: %s, errno=%d\n", __LINE__, #x, errno); \
    return 1; } } while (0)

static int
get(int fd, int level, int option)
{
    int value = -1;
    socklen_t length = sizeof(value);
    return getsockopt(fd, level, option, &value, &length) == 0 &&
        length == sizeof(value) ? value : -1;
}

static int
option(int fd)
{
    return get(fd, SOL_SOCKET, SO_NOSIGPIPE);
}

static int
tcp(int fd, int option, int value)
{
    return setsockopt(fd, IPPROTO_TCP, option, &value, sizeof(value));
}

// No concurrent reader. A short internal copy must keep advancing when
// the TCP window has room for the rest of the header and the payload.
static int
send_header(int client, int peer)
{
    static unsigned char header[20 * 1024], received[sizeof(header) + 1];
    size_t length = get(peer, SOL_SOCKET, SO_RCVBUF) >= (int)sizeof(received) ?
        sizeof(header) : 12 * 1024;
    for (size_t i = 0; i < length; ++i)
        header[i] = (unsigned char)(i * 53u);
    int fd = open("/tmp/sendfile-header", O_RDWR | O_CREAT | O_EXCL, 0600);
    CHECK(fd >= 0 && unlink("/tmp/sendfile-header") == 0);
    CHECK(write(fd, "!", 1) == 1);
    struct iovec iov = {.iov_base = header, .iov_len = length};
    struct sf_hdtr vectors = {.headers = &iov, .hdr_cnt = 1};
    off_t sent = -1;
    int flags = fcntl(client, F_GETFL);
    CHECK(flags >= 0 && fcntl(client, F_SETFL, flags | O_NONBLOCK) == 0);
    CHECK(sendfile(fd, client, 0, 1, &vectors, &sent, 0) == 0);
    CHECK(sent == (off_t)length + 1 && close(fd) == 0);
    CHECK(fcntl(client, F_SETFL, flags) == 0);
    for (size_t done = 0; done < length + 1; ) {
        ssize_t n = read(peer, received + done, length + 1 - done);
        CHECK(n > 0);
        done += (size_t)n;
    }
    CHECK(memcmp(header, received, length) == 0 && received[length] == '!');
    return 0;
}

static volatile sig_atomic_t pipes;

static void
caught(int signo)
{
    pipes++;
}

int
main(void)
{
    struct sockaddr_in addr = {.sin_len = sizeof(addr), .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t size = sizeof(addr);
    int one = 1, zero = 0;

    if (getenv("STOCK_FREEBSD_TEST"))
        CHECK(system("/sbin/ifconfig lo0 inet 127.0.0.1/8 up") == 0);
    CHECK(signal(SIGPIPE, caught) != SIG_ERR);
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    int client = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(listener >= 0 && client >= 0);
    CHECK(option(listener) == 0);
    CHECK(setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one)) == 0);
    CHECK(option(listener) == SO_NOSIGPIPE);
    CHECK(get(listener, IPPROTO_TCP, TCP_NODELAY) == 0);
    CHECK(get(listener, IPPROTO_TCP, TCP_NOPUSH) == 0);
    CHECK(get(listener, IPPROTO_TCP, TCP_KEEPIDLE) == 7200);
    CHECK(get(listener, IPPROTO_TCP, TCP_KEEPINTVL) == 75);
    CHECK(get(listener, IPPROTO_TCP, TCP_KEEPCNT) == 8);
    CHECK(tcp(listener, TCP_KEEPIDLE, -1) < 0 && errno == EINVAL);
    CHECK(tcp(listener, TCP_KEEPIDLE, 15) == 0);
    CHECK(tcp(listener, TCP_KEEPINTVL, 7) == 0);
    CHECK(tcp(listener, TCP_KEEPCNT, 3) == 0);
    CHECK(setsockopt(listener, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one)) == 0);
    CHECK(tcp(listener, TCP_NODELAY, 1) == 0);
    CHECK(tcp(listener, TCP_NOPUSH, 1) == 0);
    CHECK(bind(listener, (void *)&addr, sizeof(addr)) == 0);
    CHECK(getsockname(listener, (void *)&addr, &size) == 0 && addr.sin_port);
    CHECK(listen(listener, 1) == 0);
    CHECK(connect(client, (void *)&addr, size) == 0);
    int peer = accept(listener, NULL, NULL);
    CHECK(peer >= 0 && option(peer) == SO_NOSIGPIPE && option(client) == 0);
    // FreeBSD returns the actual flags for these TCP options.
    CHECK(get(peer, IPPROTO_TCP, TCP_NODELAY) == 4);
    CHECK(send_header(client, peer) == 0);
    CHECK(get(peer, IPPROTO_TCP, TCP_NOPUSH) == 0x1000);
    CHECK(get(peer, IPPROTO_TCP, TCP_KEEPIDLE) == 15);
    CHECK(get(peer, IPPROTO_TCP, TCP_KEEPINTVL) == 7);
    CHECK(get(peer, IPPROTO_TCP, TCP_KEEPCNT) == 3);
    CHECK(get(peer, SOL_SOCKET, SO_KEEPALIVE) == SO_KEEPALIVE);
    CHECK(tcp(peer, TCP_KEEPIDLE, 0) == 0 && get(peer, IPPROTO_TCP, TCP_KEEPIDLE) == 7200);
    CHECK(tcp(peer, TCP_KEEPINTVL, 0) == 0 && get(peer, IPPROTO_TCP, TCP_KEEPINTVL) == 75);
    CHECK(tcp(peer, TCP_KEEPCNT, 0) == 0 && get(peer, IPPROTO_TCP, TCP_KEEPCNT) == 8);
    // TCP_NOPUSH takes precedence over TCP_NODELAY. Turning it off or
    // shutting down the write side publishes the previously held bytes.
    struct pollfd p = {.fd = client, .events = POLLIN};
    char buf[2];
    CHECK(write(peer, "x", 1) == 1 && write(peer, "y", 1) == 1);
    CHECK(poll(&p, 1, 30) == 0);
    CHECK(tcp(peer, TCP_NOPUSH, 0) == 0);
    CHECK(poll(&p, 1, 500) == 1 && read(client, buf, 2) == 2);
    CHECK(buf[0] == 'x' && buf[1] == 'y');
    CHECK(tcp(peer, TCP_NOPUSH, 1) == 0);
    CHECK(write(peer, "z", 1) == 1 && poll(&p, 1, 30) == 0);
    CHECK(shutdown(peer, SHUT_WR) == 0);
    CHECK(poll(&p, 1, 500) == 1 && read(client, buf, 2) == 1 && buf[0] == 'z');
    CHECK(write(peer, "a", 1) == -1 && errno == EPIPE && pipes == 0);
    CHECK(setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &zero, sizeof(zero)) == 0);
    CHECK(option(peer) == 0 && option(listener) == SO_NOSIGPIPE);
    CHECK(send(peer, "b", 1, MSG_NOSIGNAL) == -1 && errno == EPIPE && pipes == 0);
    CHECK(write(peer, "c", 1) == -1 && errno == EPIPE && pipes == 1);
    puts("nosignal probe passed");
    return 0;
}
