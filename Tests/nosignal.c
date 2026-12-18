// A TCP listener and a peer on the guest loopback interface. No host service.
#include <sys/socket.h>
#include <netinet/in.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "nosignal line %d: %s, errno=%d\n", __LINE__, #x, errno); \
    return 1; } } while (0)

static int
option(int fd)
{
    int value = -1;
    socklen_t length = sizeof(value);
    return getsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &value, &length) == 0 &&
        length == sizeof(value) ? value : -1;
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
    CHECK(bind(listener, (void *)&addr, sizeof(addr)) == 0);
    CHECK(getsockname(listener, (void *)&addr, &size) == 0 && addr.sin_port);
    CHECK(listen(listener, 1) == 0);
    CHECK(connect(client, (void *)&addr, size) == 0);
    int peer = accept(listener, NULL, NULL);
    CHECK(peer >= 0 && option(peer) == SO_NOSIGPIPE && option(client) == 0);
    CHECK(shutdown(peer, SHUT_WR) == 0);
    CHECK(write(peer, "a", 1) == -1 && errno == EPIPE && pipes == 0);
    CHECK(setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &zero, sizeof(zero)) == 0);
    CHECK(option(peer) == 0 && option(listener) == SO_NOSIGPIPE);
    CHECK(send(peer, "b", 1, MSG_NOSIGNAL) == -1 && errno == EPIPE && pipes == 0);
    CHECK(write(peer, "c", 1) == -1 && errno == EPIPE && pipes == 1);
    puts("nosignal probe passed");
    return 0;
}
