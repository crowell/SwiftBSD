// FreeBSD 15.2 AF_LOCAL stream names, listener inheritance and half-close.
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { \
    fprintf(stderr, "socketpaths line %d failed (%s), errno %d\n", __LINE__, #test, errno); \
    return 1; } } while (0)
#define ERROR(test, code) CHECK((test) == -1 && errno == (code))

static volatile sig_atomic_t signals;

static void
caught(int sig)
{
    signals++;
}

static int
option(int fd, int name)
{
    int value = -1;
    socklen_t n = sizeof(value);
    return getsockopt(fd, SOL_SOCKET, name, &value, &n) == 0 && n == sizeof(value) ? value : -1;
}

static int
checkname(int fd, int peer, const struct sockaddr_un *name)
{
    struct sockaddr_un out;
    struct sockaddr *sa = (struct sockaddr *)&out;
    const socklen_t sizes[] = {0, 1, 3, sizeof(out)};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); ++i) {
        socklen_t n = sizes[i];
        memset(&out, 0xa5, sizeof(out));
        CHECK((peer ? getpeername(fd, sa, &n) : getsockname(fd, sa, &n)) == 0);
        CHECK(n == name->sun_len);
        size_t copied = sizes[i] < n ? sizes[i] : n;
        CHECK(memcmp(&out, name, copied) == 0);
        CHECK(((unsigned char *)&out)[copied] == 0xa5);
    }
    return 0;
}

static int
exchange(int dir, int flags)
{
    int at = flags != -1;
    struct sockaddr_un s = {.sun_family = AF_LOCAL}, c = {.sun_family = AF_LOCAL}, out;
    struct sockaddr *server = (struct sockaddr *)&s, *client = (struct sockaddr *)&c;
    struct sockaddr *addr = (struct sockaddr *)&out;
    socklen_t len = sizeof(out);
    char buf[4];
    strlcpy(s.sun_path, at ? "server" : "/tmp/socketpaths/server", sizeof(s.sun_path));
    strlcpy(c.sun_path, at ? "client" : "/tmp/socketpaths/client", sizeof(c.sun_path));
    s.sun_len = SUN_LEN(&s);
    c.sun_len = SUN_LEN(&c);
    int listener = socket(AF_LOCAL, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    int x = socket(AF_LOCAL, SOCK_STREAM, 0);
    CHECK(listener >= 0 && x >= 0);
    ERROR(getpeername(x, addr, &len), ENOTCONN);
    ERROR(accept(listener, NULL, NULL), EINVAL);
    CHECK(option(listener, SO_ACCEPTCONN) == 0);
    CHECK(setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &(int){1}, sizeof(int)) == 0);
    CHECK(setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &(int){1}, sizeof(int)) == 0);
    CHECK(option(listener, SO_NOSIGPIPE) == SO_NOSIGPIPE);
    if (at) {
        CHECK(bindat(dir, listener, server, s.sun_len) == 0);
        CHECK(bindat(dir, x, client, c.sun_len) == 0);
    } else {
        CHECK(bind(listener, server, s.sun_len) == 0);
        CHECK(bind(x, client, c.sun_len) == 0);
    }
    CHECK(listen(listener, 4) == 0 && option(listener, SO_ACCEPTCONN) == SO_ACCEPTCONN);
    ERROR(accept(listener, NULL, NULL), EAGAIN);
    CHECK((at ? connectat(dir, x, server, s.sun_len) : connect(x, server, s.sun_len)) == 0);
    // The child already exists when connect returns. Neither unlink nor
    // subsequent listener option changes should alter its peer or flags.
    CHECK(unlinkat(dir, "server", 0) == 0 && unlinkat(dir, "client", 0) == 0);
    CHECK(setsockopt(listener, SOL_SOCKET, SO_NOSIGPIPE, &(int){0}, sizeof(int)) == 0);
    ERROR(accept4(listener, NULL, NULL, 1), EINVAL);
    memset(&out, 0xa5, sizeof(out));
    len = 3;
    int y = at ? accept4(listener, addr, &len, flags) : accept(listener, addr, &len);
    CHECK(y >= 0 && len == c.sun_len && memcmp(addr, client, 3) == 0);
    CHECK((unsigned char)out.sun_path[1] == 0xa5);
    int mode = fcntl(y, F_GETFL);
    CHECK(mode >= 0 && !!(mode & O_NONBLOCK) == (!at || !!(flags & SOCK_NONBLOCK)));
    CHECK(fcntl(y, F_GETFD) == (at ? FD_CLOEXEC | FD_CLOFORK : 0));
    CHECK(option(y, SO_ACCEPTCONN) == 0 && option(y, SO_REUSEADDR) == 0);
    CHECK(option(y, SO_NOSIGPIPE) == SO_NOSIGPIPE && option(x, SO_NOSIGPIPE) == 0);
    CHECK(close(listener) == 0);
    CHECK(checkname(x, 0, &c) == 0 && checkname(x, 1, &s) == 0);
    CHECK(checkname(y, 0, &s) == 0 && checkname(y, 1, &c) == 0);

    ERROR(shutdown(y, 3), EINVAL);
    CHECK(write(y, "end", 3) == 3 && shutdown(y, SHUT_WR) == 0);
    CHECK(read(x, buf, sizeof(buf)) == 3 && !memcmp(buf, "end", 3));
    CHECK(read(x, buf, sizeof(buf)) == 0);
    CHECK(write(x, "ok", 2) == 2 && read(y, buf, sizeof(buf)) == 2 && !memcmp(buf, "ok", 2));
    signals = 0;
    ERROR(write(y, "x", 1), EPIPE);
    CHECK(signals == 0);
    CHECK(setsockopt(y, SOL_SOCKET, SO_NOSIGPIPE, &(int){0}, sizeof(int)) == 0);
    ERROR(write(y, "x", 1), EPIPE);
    CHECK(signals == 1);
    CHECK(close(x) == 0);
    ERROR(getpeername(y, addr, &len), ENOTCONN);
    CHECK(checkname(y, 0, &s) == 0 && close(y) == 0);
    return 0;
}

int
main(void)
{
    CHECK(signal(SIGPIPE, caught) != SIG_ERR);
    CHECK(mkdir("/tmp/socketpaths", 0700) == 0);
    int dir = open("/tmp/socketpaths", O_RDONLY | O_DIRECTORY);
    CHECK(dir >= 0 && chdir("/") == 0);
    CHECK(exchange(dir, -1) == 0);
    CHECK(exchange(dir, SOCK_CLOEXEC | SOCK_CLOFORK) == 0);
    CHECK(exchange(dir, SOCK_CLOEXEC | SOCK_CLOFORK | SOCK_NONBLOCK) == 0);
    CHECK(close(dir) == 0 && rmdir("/tmp/socketpaths") == 0);
    puts("socketpaths probe passed");
    return 0;
}
