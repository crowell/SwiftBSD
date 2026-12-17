// FreeBSD AF_LOCAL bindat/connectat, pathname resolution and permissions.
#include <sys/types.h>
#include <sys/socket.h>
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
    CHECK(chdir("/") == 0 && close(dir) == 0 && rmdir("/tmp/socketat") == 0);
    puts("socketat probe passed");
    return 0;
}
