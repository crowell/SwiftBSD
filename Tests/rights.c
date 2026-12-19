// FreeBSD 15.2 guest. The receiver has never opened the transferred file.
#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/socket.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/sysctl.h>
#include <sys/uio.h>
#include <limits.h>
#include <poll.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do { if (!(test)) { perror(#test); return 1; } } while (0)
// A broker can transfer a socket, then send the child setup descriptors
// through its peer before the broker has even dequeued the first message.
static int
broker(void)
{
    int outer[2], inner[2], ipc[2], input[2];
    unsigned char data = 42;
    struct iovec iov = { &data, 1 };
    union {
        struct cmsghdr align;
        unsigned char bytes[CMSG_SPACE(4 * sizeof(int))];
    } buf = {0};
    struct msghdr msg = {
        .msg_iov = &iov, .msg_iovlen = 1, .msg_control = buf.bytes,
        .msg_controllen = CMSG_SPACE(sizeof(int))
    };
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, outer) == 0);
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, inner) == 0);
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, ipc) == 0);
    CHECK(pipe(input) == 0);
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(c), &inner[1], sizeof(int));
    CHECK(sendmsg(outer[0], &msg, 0) == 1 && close(inner[1]) == 0);

    int sent[4] = { input[0], input[0], input[1], ipc[1] }, got[4], client;
    c->cmsg_len = CMSG_LEN(sizeof(sent));
    msg.msg_controllen = CMSG_SPACE(sizeof(sent));
    memcpy(CMSG_DATA(c), sent, sizeof(sent));
    CHECK(sendmsg(inner[0], &msg, 0) == 1 && close(inner[0]) == 0);
    CHECK(close(input[0]) == 0 && close(input[1]) == 0 && close(ipc[1]) == 0);

    CHECK(recvmsg(outer[1], &msg, 0) == 1 && !(msg.msg_flags & MSG_CTRUNC));
    CHECK(c->cmsg_type == SCM_RIGHTS && c->cmsg_len == CMSG_LEN(sizeof(int)));
    memcpy(&client, CMSG_DATA(c), sizeof(client));
    msg.msg_controllen = sizeof(buf.bytes);
    CHECK(recvmsg(client, &msg, MSG_CMSG_CLOEXEC) == 1 && !(msg.msg_flags & MSG_CTRUNC));
    CHECK(c->cmsg_type == SCM_RIGHTS && c->cmsg_len == CMSG_LEN(sizeof(got)));
    memcpy(got, CMSG_DATA(c), sizeof(got));
    for (int i = 0; i < 4; i++)
        CHECK(fcntl(got[i], F_GETFD) == FD_CLOEXEC);
    CHECK(write(got[2], "ab", 2) == 2);
    CHECK(read(got[0], &data, 1) == 1 && data == 'a');
    CHECK(read(got[1], &data, 1) == 1 && data == 'b');
    CHECK(write(ipc[0], "c", 1) == 1 && read(got[3], &data, 1) == 1 && data == 'c');
    for (int i = 0; i < 4; i++)
        CHECK(close(got[i]) == 0);
    CHECK(close(ipc[0]) == 0 && close(client) == 0);

    // The broker's reply carries an empty descriptor array.
    msg.msg_controllen = CMSG_SPACE(0);
    c->cmsg_len = CMSG_LEN(0);
    CHECK(sendmsg(outer[1], &msg, 0) == 1);
    data = 0;
    CHECK(recvmsg(outer[0], &msg, 0) == 1 && data == 'c');
    CHECK(msg.msg_controllen == 0 && !(msg.msg_flags & MSG_CTRUNC));
    CHECK(close(outer[0]) == 0 && close(outer[1]) == 0);
    return 0;
}

// Like libnv's fd_package_send, use one SCM_RIGHTS header per file.
// Check that sparse Capsicum grants survive coalescing and close/reuse.
static int
batch(void)
{
    enum { count = 32 };
    int s[2], ordinary, limited;
    cap_rights_t rights, got;
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, s) == 0);
    CHECK((ordinary = open("/dev/null", O_RDWR)) >= 0);
    CHECK((limited = dup(ordinary)) >= 0);
    CHECK(cap_rights_limit(limited, cap_rights_init(&rights, CAP_WRITE)) == 0);
    char byte = 'x';
    struct iovec io = { &byte, 1 };
    union {
        struct cmsghdr align;
        unsigned char bytes[count * CMSG_SPACE(sizeof(int))];
    } buf = {0};
    struct msghdr msg = {
        .msg_iov = &io, .msg_iovlen = 1, .msg_control = buf.bytes,
        .msg_controllen = sizeof(buf.bytes)
    };
    struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
    for (int i = 0; i < count; i++) {
        CHECK(c != NULL);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(int));
        int fd = (i % 4 == 3) ? limited : ordinary;
        memcpy(CMSG_DATA(c), &fd, sizeof(fd));
        c = CMSG_NXTHDR(&msg, c);
    }
    CHECK(sendmsg(s[0], &msg, 0) == 1);
    CHECK(close(s[0]) == 0 && close(ordinary) == 0 && close(limited) == 0);
    CHECK(recvmsg(s[1], &msg, MSG_CMSG_CLOEXEC) == 1 && !(msg.msg_flags & MSG_CTRUNC));
    int n = 0;
    for (c = CMSG_FIRSTHDR(&msg); c != NULL; c = CMSG_NXTHDR(&msg, c)) {
        CHECK(c->cmsg_type == SCM_RIGHTS && c->cmsg_len >= CMSG_LEN(sizeof(int)));
        size_t size = c->cmsg_len - CMSG_LEN(0);
        for (size_t j = 0; j < size; j += sizeof(int)) {
            int fd;
            memcpy(&fd, (unsigned char *)CMSG_DATA(c) + j, sizeof(fd));
            CHECK(fcntl(fd, F_GETFD) == FD_CLOEXEC);
            CHECK(write(fd, &byte, 1) == 1);
            if (n % 4 == 3) {
                CHECK(cap_rights_get(fd, &got) == 0 && !memcmp(&got, &rights, sizeof(got)));
                CHECK(read(fd, &byte, 1) == -1 && errno == ENOTCAPABLE);
            } else {
                CHECK(read(fd, &byte, 1) == 0);
            }
            CHECK(close(fd) == 0);
            n++;
        }
    }
    CHECK(n == count && close(s[1]) == 0);
    return 0;
}

// tmux sends its terminal fds in separate imsg records along with a
// vectored environment. A queued descriptor keeps the slave open.
static int
terminal(void)
{
    int pair[2], slave, out, received[2];
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    CHECK(master >= 0 && grantpt(master) == 0 && unlockpt(master) == 0);
    char *name = ptsname(master);
    CHECK(name && (slave = open(name, O_RDWR | O_NOCTTY)) >= 0);
    CHECK((out = dup(slave)) >= 0);
    cap_rights_t rights, got;
    CHECK(cap_rights_limit(out, cap_rights_init(&rights, CAP_WRITE)) == 0);
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, pair) == 0);
    union {
        struct cmsghdr align;
        unsigned char bytes[CMSG_SPACE(sizeof(int))];
    } control = {0};
    unsigned char data[IOV_MAX + 1];
    struct iovec v[IOV_MAX + 1];
    for (int i = 0; i <= IOV_MAX; i++) {
        v[i] = (struct iovec){data + i, 1};
        data[i] = (unsigned char)(i + 1);
    }
    struct msghdr m = {
        .msg_iov = v, .msg_iovlen = IOV_MAX + 1,
        .msg_control = control.bytes, .msg_controllen = sizeof(control)
    };
    struct cmsghdr *c = CMSG_FIRSTHDR(&m);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(c), &slave, sizeof(int));
    CHECK(sendmsg(pair[0], &m, 0) == -1 && errno == EMSGSIZE);
    m.msg_iovlen = 1;
    CHECK(sendmsg(pair[0], &m, 0) == 1 && close(slave) == 0);
    m.msg_iovlen = IOV_MAX;
    memcpy(CMSG_DATA(c), &out, sizeof(int));
    CHECK(sendmsg(pair[0], &m, 0) == IOV_MAX && close(out) == 0);
    for (int i = 0; i < 2; i++) {
        m.msg_iovlen = i ? IOV_MAX : 1;
        m.msg_controllen = sizeof(control);
        memset(data, 0, sizeof(data));
        CHECK(recvmsg(pair[1], &m, 0) == m.msg_iovlen && !(m.msg_flags & MSG_CTRUNC));
        c = CMSG_FIRSTHDR(&m);
        CHECK(c && c->cmsg_type == SCM_RIGHTS && c->cmsg_len == CMSG_LEN(sizeof(int)));
        memcpy(&received[i], CMSG_DATA(c), sizeof(int));
        for (int j = 0; j < m.msg_iovlen; j++)
            CHECK(data[j] == (unsigned char)(j + 1));
    }
    CHECK(isatty(received[0]));
    CHECK(cap_rights_get(received[1], &got) == 0 && !memcmp(&rights, &got, sizeof(got)));
    CHECK(read(received[1], data, 1) == -1 && errno == ENOTCAPABLE);
    CHECK(write(received[1], "abc", 3) == 3);
    CHECK(readv(master, v, 4) == 3 && !memcmp(data, "abc", 3));
    CHECK(write(master, "a\nb\n", 4) == 4);
    CHECK(readv(received[0], v, 4) == 2 && !memcmp(data, "a\n", 2));
    CHECK(readv(received[0], v, 4) == 2 && !memcmp(data, "b\n", 2));
    CHECK(close(received[0]) == 0 && close(received[1]) == 0 && close(master) == 0);
    CHECK(close(pair[0]) == 0 && close(pair[1]) == 0);
    return 0;
}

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
    // Cross five LP64 fd_mask boundaries. The low and high aliases
    // must both be reported, then both clear when the byte is consumed.
    struct rlimit limit;
    int ceiling;
    size_t length = sizeof(ceiling);
    CHECK(getrlimit(RLIMIT_NOFILE, &limit) == 0 && limit.rlim_cur >= 384);
    CHECK(sysctlbyname("kern.maxfilesperproc", &ceiling, &length, NULL, 0) == 0);
    CHECK(length == sizeof(ceiling) && ceiling >= 384);
    int high = fcntl(pair[0], F_DUPFD_CLOEXEC, 383);
    CHECK(high == 383 && fcntl(high, F_GETFD) == FD_CLOEXEC);
    CHECK(write(pair[1], "x", 1) == 1);
    fd_set set;
    FD_ZERO(&set);
    FD_SET(pair[0], &set);
    FD_SET(high, &set);
    struct timeval zero = {0};
    CHECK(select(high + 1, &set, NULL, NULL, &zero) == 2);
    CHECK(FD_ISSET(pair[0], &set) && FD_ISSET(high, &set));
    struct pollfd watch = { .fd = high, .events = POLLIN };
    CHECK(poll(&watch, 1, 0) == 1 && (watch.revents & POLLIN));
    CHECK(read(high, &payload, 1) == 1 && payload == 'x');
    struct timespec instant = {0};
    CHECK(pselect(high + 1, &set, NULL, NULL, &instant, NULL) == 0);
    CHECK(!FD_ISSET(pair[0], &set) && !FD_ISSET(high, &set));
    // Round-trip both sides of bit 32 and each mask's highest right
    // through a restricted high-numbered descriptor and its alias.
    cap_rights_t subset, observed;
    cap_rights_init(&subset, CAP_READ, CAP_CONNECT, CAP_GETPEERNAME,
        CAP_FCHROOT, CAP_PTRACE, CAP_FCNTL);
    CHECK(cap_rights_limit(high, &subset) == 0);
    CHECK(cap_fcntls_limit(high, CAP_FCNTL_GETFL) == 0);
    int alias = dup(high);
    CHECK(alias >= 0 && cap_rights_get(alias, &observed) == 0);
    CHECK(memcmp(&subset, &observed, sizeof(subset)) == 0);
    uint32_t allowed;
    CHECK(cap_fcntls_get(alias, &allowed) == 0 && allowed == CAP_FCNTL_GETFL);
    cap_rights_set(&observed, CAP_WRITE);
    CHECK(cap_rights_limit(alias, &observed) == -1 && errno == ENOTCAPABLE);
    CHECK(close(alias) == 0 && close(high) == 0);
    FD_SET(high, &set);
    CHECK(select(high + 1, &set, NULL, NULL, &zero) == -1 && errno == EBADF);

    const int options[] = { SO_SNDBUF, SO_RCVBUF };
    for (int i = 0; i < 2; ++i) {
        int size = 0;
        socklen_t len = sizeof(size);
        CHECK(getsockopt(pair[i], SOL_SOCKET, options[i], &size, &len) == 0);
        CHECK(len == sizeof(size) && size > 0);
    }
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
    // Casper passes a connected channel and a limited process descriptor.
    // Exercise a socket with a read-only grant, even after the sender closes.
    int channel[2];
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, pair) == 0);
    CHECK(socketpair(AF_LOCAL, SOCK_STREAM, 0, channel) == 0);
    cap_rights_t rights, got;
    CHECK(cap_rights_limit(channel[0], cap_rights_init(&rights, CAP_READ)) == 0);
    memset(control.bytes, 0, sizeof(control.bytes));
    msg.msg_controllen = CMSG_SPACE(sizeof(int));
    c = CMSG_FIRSTHDR(&msg);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(c), &channel[0], sizeof(int));
    CHECK(sendmsg(pair[0], &msg, 0) == 1 && close(channel[0]) == 0);
    CHECK(recvmsg(pair[1], &msg, 0) == 1 && !(msg.msg_flags & MSG_CTRUNC));
    c = CMSG_FIRSTHDR(&msg);
    CHECK(c && c->cmsg_type == SCM_RIGHTS);
    memcpy(&file, CMSG_DATA(c), sizeof(int));
    CHECK(cap_rights_get(file, &got) == 0 && memcmp(&got, &rights, sizeof(got)) == 0);
    CHECK(write(file, "x", 1) == -1 && errno == ENOTCAPABLE);
    CHECK(write(channel[1], "a", 1) == 1 && read(file, &payload, 1) == 1 && payload == 'a');
    CHECK(close(channel[1]) == 0 && close(file) == 0);
    CHECK(close(pair[0]) == 0 && close(pair[1]) == 0);

    // FreeBSD tail uses cap_fileargs for named inputs, including empty files.
    CHECK(system(": >/tmp/right-empty && /usr/bin/tail /tmp/right-empty") == 0);
    CHECK(unlink("/tmp/right-empty") == 0);
    CHECK(broker() == 0);
    CHECK(batch() == 0);
    CHECK(terminal() == 0);
    puts("rights probe passed");
    return 0;
}
