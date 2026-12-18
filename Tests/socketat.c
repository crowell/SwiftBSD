// FreeBSD AF_LOCAL bindat/connectat, pathname resolution and permissions.
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/event.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "socketat line %d failed (%s), errno %d\n",     \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static int
exchange(int dir, const char *name)
{
    struct sockaddr_un un = {.sun_family = AF_LOCAL}, peer = {0};
    struct sockaddr *addr = (struct sockaddr *)&un;
    socklen_t n = sizeof(peer);
    struct stat st;
    char c = 0;
    CHECK(strlcpy(un.sun_path, name, sizeof(un.sun_path)) < sizeof(un.sun_path));
    un.sun_len = SUN_LEN(&un);
    int server = socket(AF_LOCAL, SOCK_STREAM, 0);
    int client = socket(AF_LOCAL, SOCK_STREAM, 0);
    CHECK(server >= 0 && client >= 0);
    CHECK(bindat(-1, server, addr, un.sun_len) == -1 && errno == EBADF);
    CHECK(connectat(dir, client, addr, un.sun_len) == -1 && errno == ENOENT);
    CHECK(bindat(dir, server, addr, un.sun_len) == 0);
    CHECK(fstatat(dir, name, &st, 0) == 0 && S_ISSOCK(st.st_mode));
    CHECK(bindat(dir, client, addr, un.sun_len) == -1 && errno == EADDRINUSE);
    CHECK(listen(server, 1) == 0);
    if (geteuid() == 0) {
        pid_t pid = fork();
        CHECK(pid >= 0);
        if (pid == 0) {
            CHECK(setuid(65534) == 0);
            CHECK(connectat(dir, client, addr, un.sun_len) == -1 && errno == EACCES);
            CHECK(strlcpy(un.sun_path, "denied", sizeof(un.sun_path)) < sizeof(un.sun_path));
            CHECK(bindat(dir, client, addr, SUN_LEN(&un)) == -1 && errno == EACCES);
            _exit(0);
        }
        int status;
        CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    }
    CHECK(connectat(dir, client, addr, un.sun_len) == 0);
    int endpoint = accept(server, NULL, NULL);
    CHECK(endpoint >= 0);
    CHECK(getsockname(server, (struct sockaddr *)&peer, &n) == 0);
    CHECK(n == un.sun_len && memcmp(peer.sun_path, name, strlen(name)) == 0);
    CHECK(unlinkat(dir, name, 0) == 0);
    CHECK(write(client, "x", 1) == 1 && read(endpoint, &c, 1) == 1 && c == 'x');
    CHECK(write(endpoint, "y", 1) == 1 && read(client, &c, 1) == 1 && c == 'y');
    CHECK(close(server) == 0 && close(endpoint) == 0 && close(client) == 0);
    return 0;
}

static int
datagrams(int dir)
{
    struct sockaddr_un a = {.sun_family = AF_LOCAL, .sun_path = "server"};
    struct sockaddr_un b = {.sun_family = AF_LOCAL, .sun_path = "client"};
    struct sockaddr_un peer = {0};
    struct sockaddr *server = (struct sockaddr *)&a, *client = (struct sockaddr *)&b;
    socklen_t n = sizeof(peer);
    int x = socket(AF_LOCAL, SOCK_DGRAM | SOCK_NONBLOCK, 0);
    int y = socket(AF_LOCAL, SOCK_DGRAM | SOCK_NONBLOCK, 0);
    int z = socket(AF_LOCAL, SOCK_DGRAM | SOCK_NONBLOCK, 0);
    int w = socket(AF_LOCAL, SOCK_STREAM, 1);
    struct stat st;
    char buf[8192] = {0};
    CHECK(x >= 0 && y >= 0 && z >= 0 && w >= 0);
    CHECK(write(y, "x", 1) == -1 && errno == EDESTADDRREQ);
    CHECK(listen(x, 1) == -1 && errno == EOPNOTSUPP);
    CHECK(setsockopt(x, SOL_SOCKET, SO_REUSEADDR, &(int){1}, sizeof(int)) == 0);
    CHECK(setsockopt(x, SOL_SOCKET, SO_REUSEPORT, &(int){1}, sizeof(int)) == 0);
    CHECK(fchmod(x, 0600) == 0);
    CHECK(bindat(dir, x, server, SUN_LEN(&a)) == 0);
    CHECK(fstatat(dir, "server", &st, 0) == 0 && S_ISSOCK(st.st_mode) && (st.st_mode & 0777) == 0600);
    CHECK(fchmod(x, 0666) == -1 && errno == EINVAL);
    CHECK(setsockopt(x, SOL_SOCKET, SO_RCVBUF, &(int){81920}, sizeof(int)) == 0);
    CHECK(connectat(dir, w, server, SUN_LEN(&a)) == -1 && errno == EPROTOTYPE);
    CHECK(bind(y, client, SUN_LEN(&b)) == 0);
    int kq = kqueue();
    struct kevent ev;
    struct timespec timeout = {0};
    CHECK(kq >= 0);
    EV_SET(&ev, x, EVFILT_READ, EV_ADD, 0, 0, NULL);
    CHECK(kevent(kq, &ev, 1, NULL, 0, NULL) == 0);
    CHECK(kevent(kq, NULL, 0, &ev, 1, &timeout) == 0);
    struct iovec v[] = {{"log", 3}, {" message", 8}};
    struct msghdr msg = {.msg_name = server, .msg_namelen = SUN_LEN(&a), .msg_iov = v, .msg_iovlen = 2};
    CHECK(sendmsg(y, &msg, 0) == 11);
    CHECK(kevent(kq, NULL, 0, &ev, 1, &timeout) == 1 && ev.ident == (uintptr_t)x && ev.data == 11);
    CHECK(recvfrom(x, buf, 3, MSG_PEEK, (struct sockaddr *)&peer, &n) == 3);
    CHECK(!memcmp(buf, "log", 3) && n == SUN_LEN(&b) && !memcmp(peer.sun_path, "client", 6));
    CHECK(sendto(x, "ok", 2, 0, (struct sockaddr *)&peer, n) == 2);
    CHECK(read(y, buf, 2) == 2 && !memcmp(buf, "ok", 2));
    CHECK(recv(x, buf, 2, MSG_TRUNC) == 11);
    CHECK(read(x, buf, 1) == -1 && errno == EAGAIN);
    CHECK(sendto(z, "", 0, 0, server, SUN_LEN(&a)) == 0);
    CHECK(recv(x, buf, 2, 0) == 0);
    CHECK(connectat(dir, y, server, SUN_LEN(&a)) == 0);
    CHECK(sendto(y, "z", 1, 0, server, SUN_LEN(&a)) == -1 && errno == EISCONN);
    CHECK(connect(z, server, SUN_LEN(&a)) == 0);
    CHECK(write(y, "a", 1) == 1 && write(y, "b", 1) == 1 && write(z, "c", 1) == 1);
    CHECK(read(x, buf, 3) == 1 && buf[0] == 'c');
    CHECK(read(x, buf, 3) == 1 && buf[0] == 'a');
    CHECK(read(x, buf, 3) == 1 && buf[0] == 'b');
    CHECK(unlink("server") == 0);
    int replacement = socket(AF_LOCAL, SOCK_DGRAM | SOCK_NONBLOCK, 0);
    CHECK(replacement >= 0 && bind(replacement, server, SUN_LEN(&a)) == 0);
    for (size_t i = 0; i < sizeof(buf); i++) buf[i] = (char)i;
    CHECK(write(y, buf, sizeof(buf)) == sizeof(buf));
    CHECK(close(y) == 0);
    CHECK(read(replacement, buf, 1) == -1 && errno == EAGAIN);
    memset(buf, 0, sizeof(buf));
    CHECK(read(x, buf, sizeof(buf)) == sizeof(buf));
    for (size_t i = 0; i < sizeof(buf); i++) CHECK(buf[i] == (char)i);
    CHECK(close(x) == 0);
    CHECK(write(z, "d", 1) == -1 && errno == ECONNRESET);
    CHECK(write(z, "d", 1) == -1 && errno == EDESTADDRREQ);
    CHECK(connect(z, server, SUN_LEN(&a)) == 0);
    CHECK(write(z, "d", 1) == 1 && read(replacement, buf, 1) == 1 && buf[0] == 'd');
    CHECK(close(replacement) == 0 && close(z) == 0 && close(w) == 0 && close(kq) == 0);
    CHECK(unlink("server") == 0 && unlink("client") == 0);
    return 0;
}

int
main(void)
{
    umask(022);
    CHECK(mkdir("/tmp/socketat", 0755) == 0);
    int dir = open("/tmp/socketat", O_RDONLY | O_DIRECTORY);
    CHECK(dir >= 0);
    int file = openat(dir, "plain", O_WRONLY | O_CREAT | O_EXCL, 0600);
    int sock = socket(AF_LOCAL, SOCK_STREAM, 0);
    CHECK(file >= 0 && sock >= 0);
    struct sockaddr_un un = {.sun_family = AF_LOCAL, .sun_path = "plain"};
    struct sockaddr *addr = (struct sockaddr *)&un;
    CHECK(bindat(file, sock, addr, SUN_LEN(&un)) == -1 && errno == ENOTDIR);
    CHECK(connectat(dir, sock, addr, SUN_LEN(&un)) == -1 && errno == ENOTSOCK);
    CHECK(connectat(dir, file, addr, SUN_LEN(&un)) == -1 && errno == ENOTSOCK);
    CHECK(close(file) == 0 && close(sock) == 0 && unlinkat(dir, "plain", 0) == 0);
    CHECK(chdir("/") == 0 && exchange(dir, "relative") == 0);
    CHECK(chdir("/tmp/socketat") == 0 && exchange(AT_FDCWD, "current") == 0);
    CHECK(datagrams(dir) == 0);
    CHECK(chdir("/") == 0 && close(dir) == 0 && rmdir("/tmp/socketat") == 0);
    puts("socketat probe passed");
    return 0;
}
