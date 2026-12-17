// Exercise FreeBSD libc's SCTP wrappers and the raw iovec syscall on lo0.
#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <netinet/sctp.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "sctp line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    exit(1); } } while (0)
#define ERROR(call, e) CHECK((call) == -1 && errno == (e))
_Static_assert(sizeof(struct sctp_sndrcvinfo) == 128, "FreeBSD 15.2 ABI");

static int
endpoint(void)
{
    int fd = socket(AF_INET, SOCK_SEQPACKET, IPPROTO_SCTP);
    CHECK(fd >= 0);
    struct sctp_event_subscribe events = { .sctp_data_io_event = 1 };
    CHECK(setsockopt(fd, IPPROTO_SCTP, SCTP_EVENTS, &events, sizeof(events)) == 0);
    return fd;
}

static void
ready(int fd)
{
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    CHECK(poll(&pfd, 1, 3000) == 1 && (pfd.revents & POLLIN));
}

static struct sctp_sndrcvinfo
receive(int fd, const char *expected, unsigned stream, unsigned ppid)
{
    struct sctp_sndrcvinfo info;
    struct sockaddr_in sender;
    socklen_t size = sizeof(sender);
    int flags = 0;
    char data[128];
    ready(fd);
    ssize_t n = sctp_recvmsg(fd, data, sizeof(data), (struct sockaddr *)&sender, &size, &info, &flags);
    CHECK(n == (ssize_t)strlen(expected) && memcmp(data, expected, n) == 0);
    CHECK((flags & MSG_EOR) != 0 && !(flags & MSG_NOTIFICATION));
    CHECK(size == sizeof(sender) && sender.sin_addr.s_addr == htonl(INADDR_LOOPBACK) && sender.sin_port != 0);
    CHECK(info.sinfo_ppid == htonl(ppid) && info.sinfo_stream == stream);
    CHECK(info.sinfo_assoc_id != 0);
    return info;
}

static unsigned
association_count(int fd)
{
    unsigned value;
    socklen_t n = sizeof(value);
    CHECK(getsockopt(fd, IPPROTO_SCTP, SCTP_GET_ASSOC_NUMBER, &value, &n) == 0);
    CHECK(n == sizeof(value));
    return value;
}

static void
ancillary(int fd, int peer, struct sockaddr *to, sctp_assoc_t id)
{
    int mode = 1;
    CHECK(setsockopt(peer, IPPROTO_SCTP, SCTP_RECVRCVINFO, &mode, sizeof(mode)) == 0);
    struct sctp_sndinfo sender = { .snd_sid = 4, .snd_ppid = htonl(54321) };
    struct iovec out[] = {{ "hello", 5 }, { "world", 5 }};
    CHECK(sctp_sendv(fd, out, 2, to, 1, &sender, sizeof(sender), SCTP_SENDV_SNDINFO, 0) == 10);
    CHECK(sender.snd_assoc_id != 0 && sender.snd_assoc_id == sctp_getassocid(fd, to));
    ready(peer);
    char first[3], second[7];
    struct iovec in[] = {{ first, 3 }, { second, 7 }};
    struct sctp_rcvinfo receiver;
    socklen_t len = sizeof(receiver);
    unsigned type;
    int flags = 0;
    CHECK(sctp_recvv(peer, in, 2, NULL, NULL, &receiver, &len, &type, &flags) == 10);
    CHECK((flags & MSG_EOR) && type == SCTP_RECVV_RCVINFO && len == sizeof(receiver));
    CHECK(!memcmp(first, "hel", 3) && !memcmp(second, "loworld", 7));
    CHECK(receiver.rcv_sid == sender.snd_sid && receiver.rcv_ppid == sender.snd_ppid);
    CHECK(receiver.rcv_assoc_id == id);
}

int
main(void)
{
    int server = endpoint(), a = endpoint(), b = endpoint();
    struct sockaddr_in addr = { .sin_len = sizeof(addr), .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    struct sockaddr *to = (struct sockaddr *)&addr;
    socklen_t len = sizeof(addr);
    CHECK(bind(server, to, len) == 0 && listen(server, 4) == 0);
    CHECK(getsockname(server, to, &len) == 0 && addr.sin_port != 0);
    ERROR(sctp_peeloff(-1, 777), EBADF);
    int wrong = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(wrong >= 0);
    ERROR(sctp_peeloff(wrong, 777), EOPNOTSUPP);
    ERROR(sctp_send(wrong, "x", 1, NULL, 0), EOPNOTSUPP);
    CHECK(close(wrong) == 0);
    ERROR(sctp_peeloff(server, 777), ENOENT);
    CHECK(association_count(server) == 0);
    CHECK(sctp_sendmsg(a, "first", 5, to, len, htonl(78), 0, 3, 0, 0) == 5);
    struct sctp_sndrcvinfo first = receive(server, "first", 3, 78);
    struct sctp_sndrcvinfo tx = {
        .sinfo_stream = 2, .sinfo_ppid = htonl(0x1234), .sinfo_flags = SCTP_UNORDERED
    };
    struct iovec vec[2] = {{ "sec", 3 }, { "ond", 3 }};
    CHECK(syscall(SYS_sctp_generic_sendmsg_iov, b, vec, 2, to, len, &tx, 0) == 6);
    struct sctp_sndrcvinfo second = receive(server, "second", 2, 0x1234);
    CHECK(first.sinfo_assoc_id != second.sinfo_assoc_id && (second.sinfo_flags & SCTP_UNORDERED));
    CHECK(association_count(server) == 2);
    uint32_t list[3];
    socklen_t listlen = sizeof(list);
    CHECK(getsockopt(server, IPPROTO_SCTP, SCTP_GET_ASSOC_ID_LIST, list, &listlen) == 0);
    CHECK(listlen == sizeof(list) && list[0] == 2);
    CHECK((list[1] == first.sinfo_assoc_id && list[2] == second.sinfo_assoc_id) ||
          (list[1] == second.sinfo_assoc_id && list[2] == first.sinfo_assoc_id));
    tx.sinfo_flags = 0;
    tx.sinfo_assoc_id = first.sinfo_assoc_id;
    CHECK(sctp_send(server, "one", 3, &tx, 0) == 3);
    receive(a, "one", 2, 0x1234);
    CHECK(sctp_sendmsg(a, "queued", 6, to, len, htonl(99), 0, 3, 0, 0) == 6);
    ready(server);
    cap_rights_t rights;
    int limited = dup(server);
    CHECK(limited >= 0 && cap_rights_limit(limited, cap_rights_init(&rights, CAP_RECV)) == 0);
    ERROR(sctp_peeloff(limited, first.sinfo_assoc_id), ENOTCAPABLE);
    ERROR(sctp_send(limited, "denied", 6, &tx, 0), ENOTCAPABLE);
    CHECK(close(limited) == 0);
    limited = dup(server);
    CHECK(limited >= 0 && cap_rights_limit(limited,
        cap_rights_init(&rights, CAP_RECV, CAP_SEND, CAP_PEELOFF, CAP_EVENT)) == 0);
    int child = sctp_peeloff(limited, first.sinfo_assoc_id);
    CHECK(child >= 0 && close(limited) == 0);
    cap_rights_t got;
    CHECK(cap_rights_get(child, &got) == 0 && cap_rights_contains(&rights, &got));
    CHECK(association_count(server) == 1);
    ERROR(sctp_peeloff(server, first.sinfo_assoc_id), ENOENT);
    ERROR(sctp_peeloff(child, first.sinfo_assoc_id), EOPNOTSUPP);
    struct sctp_sndrcvinfo next = receive(child, "queued", 3, 99);
    CHECK(next.sinfo_ssn == first.sinfo_ssn + 1);
    CHECK(sctp_sendmsg(b, "still", 5, to, len, 0, 0, 1, 0, 0) == 5);
    CHECK(receive(server, "still", 1, 0).sinfo_assoc_id == second.sinfo_assoc_id);
    ancillary(b, server, to, second.sinfo_assoc_id);
    CHECK(close(server) == 0);
    CHECK(write(child, "answer", 6) == 6);
    receive(a, "answer", 0, 0);
    CHECK(sctp_sendmsg(a, "xyz", 3, to, len, 0, 0, 1, 0, 0) == 3);
    ready(child);
    char data[3];
    int flags = MSG_PEEK;
    CHECK(sctp_recvmsg(child, data, 2, NULL, NULL, NULL, &flags) == 2);
    CHECK(!(flags & MSG_EOR) && !memcmp(data, "xy", 2));
    flags = 0;
    CHECK(sctp_recvmsg(child, data, 2, NULL, NULL, NULL, &flags) == 2);
    CHECK(!(flags & MSG_EOR) && !memcmp(data, "xy", 2));
    flags = 0;
    CHECK(sctp_recvmsg(child, data, 2, NULL, NULL, NULL, &flags) == 1);
    CHECK((flags & MSG_EOR) && data[0] == 'z');
    flags = MSG_DONTWAIT;
    ERROR(sctp_recvmsg(child, data, sizeof(data), NULL, NULL, NULL, &flags), EAGAIN);
    // Force a blocking receive to retry after another process sends.
    // The flags pointer is the seventh syscall argument on both ABIs.
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        usleep(50000);
        _exit(sctp_sendmsg(a, "retry", 5, to, len, htonl(17), 0, 0, 0, 0) == 5 ? 0 : 1);
    }
    flags = 0;
    char head[2], tail[3];
    struct iovec in[] = {{head, 2}, {tail, 3}};
    struct sctp_sndrcvinfo after;
    CHECK(syscall(SYS_sctp_generic_recvmsg, child, in, 2, NULL, NULL, &after, &flags) == 5);
    CHECK((flags & MSG_EOR) && after.sinfo_ppid == htonl(17));
    CHECK(!memcmp(head, "re", 2) && !memcmp(tail, "try", 3));
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(close(a) == 0 && close(b) == 0 && close(child) == 0);
    puts("sctp probe passed");
    return 0;
}
