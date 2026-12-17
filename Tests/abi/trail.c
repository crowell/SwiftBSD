// Run only in the disposable reference and SwiftBSD guests. The audit
// condition and trail are global. Never rotate an existing active trail.
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/sysctl.h>
#include <bsm/audit.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "trail line %d: %s errno %d\n", __LINE__, #x, errno); goto out; } } while (0)
#define ERR(x, e) CHECK((x) == -1 && errno == (e))

// AUT_HEADER32 (version 11) followed by a BSM AUT_TRAILER, big-endian.
static const unsigned char row[] = {
    0x14,0,0,0,25,11,0,0,0,0,0,0,0,1,0,0,0,0, 0x13,0xb1,5,0,0,0,25
};

int main(void)
{
    int fd = -1, ready = 0, failed = 1, status, mode = 0, policy = 0;
    unsigned char data[sizeof(row) * 2];
    char path[] = "/tmp/trail.XXXXXX", ident[64];
    size_t n = sizeof(ident);
    au_qctrl_t q = {0};
    const char *stock = getenv("STOCK_FREEBSD_TEST");
    if ((!stock || strcmp(stock, "1") != 0) &&
        (sysctlbyname("kern.ident", ident, &n, NULL, 0) || n != sizeof("SwiftBSD") ||
         memcmp(ident, "SwiftBSD", n)))
        return 1;
    CHECK(auditon(A_GETCOND, &mode, 4) == 0 && mode == AUC_NOAUDIT);
    CHECK(auditon(A_GETPOLICY, &policy, 4) == 0 && policy == AUDIT_CNT);
    CHECK(auditon(A_GETQCTRL, &q, sizeof(q)) == 0 && q.aq_bufsz == MAXAUDITDATA);
    ERR(auditon(A_GETCOND, &mode, 1), EINVAL);
    ERR(auditon(A_GETCOND, NULL, 4), EFAULT);
    ERR(auditctl(NULL), EINVAL);
    ERR(auditctl("/tmp/missing-trail"), ENOENT);
    ERR(audit(row, 0), EINVAL);
    ERR(audit(row, MAXAUDITDATA + 1), EINVAL);
    CHECK(audit(row, sizeof(row)) == 0);
    fd = mkstemp(path);
    CHECK(fd >= 0 && auditctl(path) == 0);
    ready = 1;
    CHECK(auditon(A_GETCOND, &mode, sizeof(mode)) == 0 && mode == AUC_AUDITING);
    ERR(audit(NULL, 5), EFAULT);
    ERR(audit("invalid", 7), EINVAL);
    CHECK(audit(row, sizeof(row)) == 0);
    pid_t pid = fork();
    if (pid == 0) {
        if (setuid(65534)) _exit(3);
        if (auditctl(NULL) != -1 || errno != EPERM) _exit(4);
        if (auditon(A_GETCOND, &mode, 4) != -1 || errno != EPERM) _exit(5);
        if (audit(row, sizeof(row)) != -1 || errno != EPERM) _exit(6);
        _exit(0);
    }
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid && status == 0);
    mode = AUC_NOAUDIT;
    CHECK(auditon(A_SETCOND, &mode, 4) == 0);
    CHECK(auditon(A_GETCOND, &mode, 4) == 0 && mode == AUC_NOAUDIT);
    mode = AUC_AUDITING;
    CHECK(auditon(A_SETCOND, &mode, 4) == 0);
    CHECK(audit(row, sizeof(row)) == 0);
    mode = AUC_DISABLED;
    CHECK(auditon(A_SETCOND, &mode, 4) == 0);
    ready = 0;
    CHECK(auditon(A_GETCOND, &mode, 4) == 0 && mode == AUC_NOAUDIT);
    CHECK(read(fd, data, sizeof(data)) == sizeof(data));
    CHECK(!memcmp(row, data, sizeof(row)) && !memcmp(row, data + sizeof(row), sizeof(row)));
    puts("trail probe passed");
    failed = 0;
out:
    if (ready) {
        mode = AUC_DISABLED;
        auditon(A_SETCOND, &mode, 4);
    }
    if (fd >= 0) { close(fd); unlink(path); }
    return failed;
}
