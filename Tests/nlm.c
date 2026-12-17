// Exercise one kernel NLM service on the guest's IPv4 loopback. The stock
// VM runs its own rpcbind and rpc.statd. SwiftBSD uses the small responders
// below to check the RPCBIND and NSM datagrams independently of rpc.lockd.
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "nlm line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define SERVICE 22529
#define MONITOR 22530

static struct sockaddr_in
address(int port)
{
    return (struct sockaddr_in){.sin_len = sizeof(struct sockaddr_in),
        .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK), .sin_port = htons(port)};
}

static int
endpoint(int port)
{
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in sin = address(port);
    if (fd >= 0 && bind(fd, (struct sockaddr *)&sin, sizeof(sin)) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static ssize_t
receive(int fd, uint32_t *words, struct sockaddr_in *from)
{
    socklen_t n = sizeof(*from);
    struct pollfd pollfd = {.fd = fd, .events = POLLIN};
    if (poll(&pollfd, 1, 4000) != 1)
        return -1;
    ssize_t bytes = recvfrom(fd, words, 256, 0, (struct sockaddr *)from, &n);
    if (bytes < 0 || n != sizeof(*from) || from->sin_addr.s_addr != htonl(INADDR_LOOPBACK))
        return -1;
    return bytes;
}

static int
handshake(int mapper, int status)
{
    struct sockaddr_in from;
    for (int step = 0; step < 3; step++) {
        int fd = step == 2 ? status : mapper;
        uint32_t in[64] = {0}, out[12] = {0};
        ssize_t bytes = receive(fd, in, &from);
        CHECK(bytes >= 68 && ntohs(from.sin_port) < 1024);
        CHECK(in[1] == 0 && ntohl(in[2]) == 2);
        CHECK(ntohl(in[3]) == (step == 2 ? 100024 : 100000));
        CHECK(ntohl(in[4]) == (step == 2 ? 1 : 4));
        CHECK(ntohl(in[5]) == (step == 0 ? 3 : step == 1 ? 1 : 4));
        CHECK(ntohl(in[6]) == 1 && ntohl(in[7]) == 28);
        out[0] = in[0];
        out[1] = htonl(1); // accepted reply, NULL verifier and SUCCESS
        size_t len = 28;
        if (step == 0) {
            CHECK(bytes == 92 && ntohl(in[17]) == 100024 && ntohl(in[18]) == 1);
            CHECK(ntohl(in[19]) == 3 && memcmp(in + 20, "udp", 3) == 0);
            out[6] = htonl(14);
            memcpy(out + 7, "127.0.0.1.88.2", 14);
            len = 44;
        } else if (step == 1) {
            CHECK(bytes == 108 && ntohl(in[17]) == 100021 && ntohl(in[18]) == 4);
            CHECK(ntohl(in[21]) == 14 && memcmp(in + 22, "127.0.0.1.88.1", 14) == 0);
            out[6] = htonl(1);
        } else {
            CHECK(bytes == 92 && ntohl(in[17]) == 7 && memcmp(in + 18, "NFS NLM", 7) == 0);
            out[6] = htonl(3);
        }
        CHECK(sendto(fd, out, len, 0, (struct sockaddr *)&from, sizeof(from)) == (ssize_t)len);
    }
    return 0;
}

static int
call(int fd, int proc, int reclaim, int expected)
{
    struct sockaddr_in to = address(SERVICE), from;
    uint32_t request[] = {
        0x47a20000 + proc + 100 * reclaim, 0, 2, 100021, 4, proc,
        1, 24, 0, 4, 0x74657374, 0, 0, 0, 0, 0, // AUTH_SYS and NULL verifier
        4, 0x12345678, 0, 1, 4, 0x74657374, 28,
        0x10203040, 1, 2, 3, 4, 5, 6, // fh with no corresponding mount
        4, 0x76343031, 103, 0, 0, 0, 1, reclaim, 3
    };
    uint32_t reply[64] = {0};
    // LOCK includes a reclaim flag and a monitor state. CANCEL has no
    // trailer, TEST omits block, and UNLOCK omits both block and exclusive.
    size_t n = proc == 0 ? 64 : sizeof(request) - (proc == 2 ? 0 : 8);
    size_t omit = proc == 1 ? 1 : proc == 4 ? 2 : 0;
    if (omit) {
        n -= omit * 4;
        memmove(request + 18, request + 18 + omit, n - 18 * 4);
    }
    for (size_t i = 0; i < n / 4; i++)
        request[i] = htonl(request[i]);
    CHECK(sendto(fd, request, n, 0, (struct sockaddr *)&to, sizeof(to)) == (ssize_t)n);
    ssize_t bytes = receive(fd, reply, &from);
    CHECK(bytes == (proc ? 36 : 24) && from.sin_port == to.sin_port);
    CHECK(reply[0] == request[0] && ntohl(reply[1]) == 1 && reply[2] == 0);
    CHECK(reply[3] == 0 && reply[4] == 0 && reply[5] == 0);
    if (proc)
        CHECK(ntohl(reply[6]) == 4 && ntohl(reply[7]) == 0x12345678 && ntohl(reply[8]) == expected);
    return 0;
}

static void
finish(int sig)
{
}

static int
serve(int grace)
{
    int stock = getenv("STOCK_FREEBSD_TEST") != NULL;
    int mapper = stock ? -1 : endpoint(111);
    int status = stock ? -1 : endpoint(MONITOR);
    int client = endpoint(0);
    CHECK(stock || (mapper >= 0 && status >= 0));
    CHECK(client >= 0);
    char *addresses[] = {"udp", "127.0.0.1.88.1"};
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(signal(SIGUSR1, finish) != SIG_ERR);
        CHECK(syscall(SYS_nlm_syscall, 0, grace, 1, addresses) == 0);
        _exit(0);
    }
    if (stock)
        sleep(1);
    else
        CHECK(handshake(mapper, status) == 0);
    CHECK(call(client, 0, 0, 0) == 0);
    for (int proc = 1; proc <= 4; proc++)
        CHECK(call(client, proc, 0, grace ? 4 : 7) == 0);
    CHECK(call(client, 2, 1, 7) == 0);
    CHECK(kill(child, SIGUSR1) == 0);
    int ret;
    CHECK(waitpid(child, &ret, 0) == child && ret == 0);
    close(client);
    if (!stock) {
        close(mapper);
        close(status);
    }
    int released = endpoint(SERVICE);
    CHECK(released >= 0);
    close(released);
    return 0;
}

int
main(void)
{
    CHECK(serve(60) == 0);
    CHECK(serve(0) == 0);
    puts("nlm probe passed");
    return 0;
}
