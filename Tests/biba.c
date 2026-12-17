// Opt-in MAC/Biba comparison. Stock FreeBSD uses a disposable multilabel
// UFS2 filesystem. SwiftBSD backs these labels on volatile scratch inodes.
#include <sys/types.h>
#include <sys/mac.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/ucred.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "biba line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define ERROR(e, n) CHECK((e) == -1 && errno == (n))
#define GET(e, text) do { strcpy(buf, "biba"); CHECK((e) == 0 && !strcmp(buf, "biba/" text)); } while (0)
#define SET(e, text) do { strcpy(buf, "biba/" text); CHECK((e) == 0); } while (0)
#define FILE1 "/tmp/level"
#define LINK1 "/tmp/byname"
#define HARD1 "/tmp/byinode"
#define INITIAL "high(low-high)"

// The child narrows its label even as root. A valid relabel cannot
// expand the resulting authority or circumvent open-time checks.
static int
child(int fd)
{
    char buf[128];
    struct mac m = { sizeof(buf), buf };
    struct setcred cred = SETCRED_INITIALIZER;
    struct stat st;
    int n;

    GET(mac_get_proc(&m), INITIAL);
    cred.sc_label = &m;
    SET(setcred(SETCREDF_MAC_LABEL, &cred, sizeof(cred)), "10:1(1-30:1+2)");
    CHECK(issetugid());
    GET(mac_get_proc(&m), "10:1(1-30:1+2)");
    GET(mac_get_pid(getppid(), &m), INITIAL);
    ERROR(kill(getppid(), 0), EACCES);
    strcpy(buf, "biba/31");
    ERROR(mac_set_proc(&m), EPERM);
    strcpy(buf, "biba/20:3");
    ERROR(mac_set_proc(&m), EPERM);
    strcpy(buf, "biba/(lo-hi)");
    ERROR(mac_set_proc(&m), EPERM);
    strcpy(buf, "biba/equal");
    ERROR(mac_set_proc(&m), EPERM);
    GET(mac_get_proc(&m), "10:1(1-30:1+2)");

    // The child can read up but cannot write up. Relabeling the inode
    // beyond the authorized range is rejected before changing its label.
    CHECK((n = open(FILE1, O_RDONLY)) >= 0 && close(n) == 0);
    ERROR(open(FILE1, O_WRONLY | O_TRUNC), EACCES);
    ERROR(chmod(FILE1, 0644), EACCES);
    CHECK(stat(FILE1, &st) == 0 && st.st_size == 1);
    strcpy(buf, "biba/hi");
    ERROR(mac_set_fd(fd, &m), EPERM);
    GET(mac_get_fd(fd, &m), "20:1+2");

    SET(mac_set_proc(&m), "20:1+2");
    GET(mac_get_proc(&m), "20:1+2(1-30:1+2)");
    CHECK((n = open(FILE1, O_RDWR)) >= 0 && close(n) == 0);
    SET(mac_set_fd(fd, &m), "2");
    GET(mac_get_file(FILE1, &m), "2");
    ERROR(open(FILE1, O_RDONLY), EACCES);
    CHECK((n = open(FILE1, O_WRONLY)) >= 0 && close(n) == 0);
    return 0;
}

int
main(void)
{
    char buf[128];
    struct mac m = { sizeof(buf), buf };
    struct setcred cred = SETCRED_INITIALIZER;
    size_t len;
    unsigned long mask = 0;
    pid_t pid;
    int status, fd, dupfd;
    struct stat st;
    int enabled = 0;

    CHECK(mac_is_present("biba") == 1);
    len = sizeof(enabled);
    CHECK(sysctlbyname("security.mac.biba.enabled", &enabled, &len, NULL, 0) == 0 && enabled == 1);
    len = sizeof(mask);
    CHECK(sysctlbyname("security.mac.labeled", &mask, &len, NULL, 0) == 0 && (mask & 5) == 5);
    GET(mac_get_proc(&m), INITIAL);
    GET(mac_get_pid(getpid(), &m), INITIAL);
    strcpy(buf, "biba,?missing,?biba");
    CHECK(mac_get_proc(&m) == 0 && !strcmp(buf, "biba/" INITIAL ",biba/" INITIAL));
    strcpy(buf, "biba,missing");
    ERROR(mac_get_proc(&m), EINVAL);
    CHECK(!strcmp(buf, "biba,missing"));
    strcpy(buf, "biba");
    m.m_buflen = 5;
    ERROR(mac_get_proc(&m), EINVAL);
    CHECK(!strcmp(buf, "biba"));
    m.m_buflen = sizeof(buf);
    ERROR(mac_get_file(FILE1, &m), ENOENT);
    ERROR(mac_get_file(NULL, NULL), EFAULT);
    ERROR(mac_get_fd(-1, &m), EBADF);

    GET(mac_get_file("/bin/sh", &m), "high");
    GET(mac_get_file("/dev/null", &m), "equal");
    strcpy(buf, "biba/lo");
    ERROR(mac_set_file("/bin/sh", &m), EOPNOTSUPP);
    strcpy(buf, "biba/20(0-19)");
    cred.sc_uid = 65534;
    cred.sc_label = &m;
    ERROR(setcred(SETCREDF_UID | SETCREDF_MAC_LABEL, &cred, sizeof(cred)), EINVAL);
    CHECK(geteuid() == 0 && !issetugid());
    strcpy(buf, "biba/400:257");
    ERROR(mac_set_proc(&m), EINVAL);
    strcpy(buf, "biba/65536");
    ERROR(mac_set_proc(&m), EINVAL);
    strcpy(buf, "biba/4(5-1)");
    ERROR(mac_set_proc(&m), EINVAL);

    fd = open(FILE1, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0 && write(fd, "x", 1) == 1);
    CHECK((dupfd = dup(fd)) >= 0);
    CHECK(link(FILE1, HARD1) == 0 && symlink(FILE1, LINK1) == 0);
    GET(mac_get_fd(dupfd, &m), "high");
    SET(mac_set_file(LINK1, &m), "65535:256+65+1+1");
    GET(mac_get_fd(fd, &m), "65535:1+65+256");
    GET(mac_get_file(HARD1, &m), "65535:1+65+256");
    GET(mac_get_link(LINK1, &m), "high");
    SET(mac_set_link(LINK1, &m), "80");
    GET(mac_get_link(LINK1, &m), "80");
    ERROR(mac_get_file(LINK1, &m), EACCES);
    ERROR(readlink(LINK1, buf, sizeof(buf)), EACCES);
    SET(mac_set_link(LINK1, &m), "hi");
    SET(mac_set_fd(dupfd, &m), "20:2+1");
    GET(mac_get_file(LINK1, &m), "20:1+2");
    strcpy(buf, "biba/lo(lo-hi)");
    ERROR(mac_set_fd(fd, &m), EINVAL);
    ERROR(stat(FILE1, &st), EACCES);
    ERROR(open(FILE1, O_RDONLY), EACCES);
    CHECK(close(dupfd) == 0);

    CHECK((pid = fork()) >= 0);
    if (pid == 0)
        _exit(child(fd));
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    GET(mac_get_proc(&m), INITIAL);
    GET(mac_get_file(HARD1, &m), "2");
    CHECK(unlink(LINK1) == 0 && unlink(FILE1) == 0 && unlink(HARD1) == 0);
    GET(mac_get_fd(fd, &m), "2");
    CHECK(close(fd) == 0);
    CHECK((fd = open(FILE1, O_CREAT | O_EXCL | O_RDWR, 0600)) >= 0);
    GET(mac_get_fd(fd, &m), "high");
    CHECK(close(fd) == 0 && unlink(FILE1) == 0);
    puts("biba probe passed");
    return 0;
}
