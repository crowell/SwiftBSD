// FreeBSD 15.2 guest. The receiver has never opened the transferred file.
#include <sys/socket.h>
#include <sys/wait.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { perror(#test); return 1; } } while (0)
int
main(void)
{
    int pair[2], status;
    unsigned char payload = 0;
    struct iovec iov = { &payload, 1 };
    union {
        struct cmsghdr align;
        unsigned char bytes[CMSG_SPACE(sizeof(int)) + CMSG_SPACE(sizeof(struct cmsgcred))];
    } control = {0};
    struct msghdr msg = {
        .msg_iov = &iov, .msg_iovlen = 1,
        .msg_control = control.bytes, .msg_controllen = sizeof(control.bytes)
    };
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, pair) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(close(pair[0]) == 0);
        int file = open("/tmp/right", O_CREAT | O_EXCL | O_RDWR, 0600);
        CHECK(file >= 0);
        CHECK(unlink("/tmp/right") == 0);
        CHECK(write(file, "ab", 2) == 2);
        CHECK(lseek(file, 1, SEEK_SET) == 1);
        struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(file));
        memcpy(CMSG_DATA(c), &file, sizeof(file));
        c = CMSG_NXTHDR(&msg, c);
        CHECK(c != NULL);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_CREDS;
        c->cmsg_len = CMSG_LEN(sizeof(struct cmsgcred));
        payload = 17;
        CHECK(sendmsg(pair[1], &msg, 0) == 1);
        CHECK(close(file) == 0);
        _exit(0);
    }
    CHECK(close(pair[1]) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(recvmsg(pair[0], &msg, MSG_CMSG_CLOEXEC | MSG_CMSG_CLOFORK) == 1);
    CHECK(payload == 17 && !(msg.msg_flags & MSG_CTRUNC));
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    CHECK(c && c->cmsg_type == SCM_RIGHTS && c->cmsg_len == CMSG_LEN(sizeof(int)));
    int file;
    memcpy(&file, CMSG_DATA(c), sizeof(file));
    c = CMSG_NXTHDR(&msg, c);
    CHECK(c && c->cmsg_type == SCM_CREDS && c->cmsg_len == CMSG_LEN(sizeof(struct cmsgcred)));
    struct cmsgcred cred;
    memcpy(&cred, CMSG_DATA(c), sizeof(cred));
    CHECK(cred.cmcred_pid == pid && cred.cmcred_uid == getuid());
    CHECK(fcntl(file, F_GETFD) == (FD_CLOEXEC | FD_CLOFORK));
    CHECK(read(file, &payload, 1) == 1 && payload == 'b');
    CHECK(close(file) == 0 && close(pair[0]) == 0);
    puts("rights probe passed");
    return 0;
}
