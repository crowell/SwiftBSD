// The stock FreeBSD 15.2 GENERIC kernels include the MAC framework and
// start without label policies. Compare a fresh boot on each architecture.
#include <sys/types.h>
#include <sys/mac.h>
#include <sys/mman.h>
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
    fprintf(stderr, "mac line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define ERROR(e, n) CHECK((e) == -1 && errno == (n))

int
main(void)
{
    unsigned version = 0;
    unsigned long mask = ~0UL;
    size_t n = sizeof(mask);
    char name[MAC_MAX_POLICY_NAME + 1];
    char buf[64] = "?notloaded,?biba";
    struct mac label = {sizeof(buf), buf};
    struct setcred cred = SETCRED_INITIALIZER;
    mac_t defaults;
    char *args[] = {"true", NULL};
    int status, fd;
    pid_t pid;

    CHECK(signal(SIGSYS, SIG_IGN) != SIG_ERR);
    CHECK(mac_is_present(NULL) == 1 && mac_is_present("biba") == 0);
    ERROR(sysctlbyname("security.mac", &mask, &n, NULL, 0), EISDIR);
    n = sizeof(mask);
    CHECK(sysctlbyname("security.mac.labeled", &mask, &n, NULL, 0) == 0);
    CHECK(n == sizeof(mask) && mask == 0);
    n = sizeof(version);
    CHECK(sysctlbyname("security.mac.version", &version, &n, NULL, 0) == 0);
    CHECK(n == sizeof(version) && version == 6);

    CHECK(mac_prepare_process_label(&defaults) == 0);
    CHECK(mac_get_proc(defaults) == 0 && defaults->m_string[0] == 0);
    CHECK(mac_free(defaults) == 0);
    CHECK(mac_get_pid(getpid(), &label) == 0 && !buf[0] && buf[1] == 'n');
    strcpy(buf, "?mls,?biba");
    CHECK(mac_get_pid(getppid(), &label) == 0 && !buf[0]);
    strcpy(buf, "?mls,biba");
    ERROR(mac_get_proc(&label), EINVAL);
    CHECK(strcmp(buf, "?mls,biba") == 0);
    ERROR(mac_get_pid(999999, &label), ESRCH);
    ERROR(mac_get_pid(999999, NULL), EFAULT);
    strcpy(buf, "?a,");
    ERROR(mac_get_proc(&label), EINVAL);
    strcpy(buf, "?x");
    label.m_buflen = 2;
    ERROR(mac_get_proc(&label), ENAMETOOLONG);
    label.m_buflen = 1;
    ERROR(mac_get_proc(&label), EINVAL);
    label.m_buflen = MAC_MAX_LABEL_BUF_LEN + 1;
    ERROR(mac_get_proc(&label), EINVAL);
    label.m_buflen = MAC_MAX_LABEL_BUF_LEN;
    CHECK(mac_get_proc(&label) == 0 && !buf[0]);
    // Copyin can read this string, but the single-byte copyout must fail.
    label.m_string = (char *)"?unknown";
    ERROR(mac_get_proc(&label), EFAULT);
    label.m_string = buf;
    label.m_buflen = sizeof(buf);
    strcpy(buf, "?biba");

    // Object label masks gate pathname lookup before reading either
    // pointer. Descriptor requests copy the label and look up the fd first.
    ERROR(mac_get_file(NULL, NULL), EINVAL);
    ERROR(mac_set_file("missing", &label), EINVAL);
    ERROR(mac_get_link("missing", &label), EINVAL);
    ERROR(mac_set_link(NULL, NULL), EINVAL);
    ERROR(mac_get_fd(-1, NULL), EFAULT);
    ERROR(mac_set_fd(-1, &label), EBADF);
    fd = open("/bin/sh", O_RDONLY);
    CHECK(fd >= 0);
    ERROR(mac_get_fd(fd, &label), EINVAL);
    ERROR(mac_set_fd(fd, &label), EINVAL);
    CHECK(close(fd) == 0);
    ERROR(mac_get_fd(fd, &label), EBADF);

    memset(name, 'x', sizeof(name));
    name[MAC_MAX_POLICY_NAME] = 0;
    ERROR(mac_syscall(name, 0, NULL), ENAMETOOLONG);
    name[MAC_MAX_POLICY_NAME - 1] = 0;
    ERROR(mac_syscall(name, 0, NULL), ENOSYS);
    ERROR(mac_syscall(NULL, 0, NULL), EFAULT);

    CHECK(geteuid() == 0 && !issetugid());
    ERROR(mac_set_proc(NULL), EFAULT);
    strcpy(buf, "unknown/1");
    ERROR(mac_set_proc(&label), EINVAL);
    cred.sc_uid = 65534;
    ERROR(setcred(SETCREDF_UID | SETCREDF_MAC_LABEL, &cred, sizeof(cred)), EFAULT);
    cred.sc_label = &label;
    ERROR(setcred(SETCREDF_UID | SETCREDF_MAC_LABEL, &cred, sizeof(cred)), EINVAL);
    CHECK(geteuid() == 0 && !issetugid());

    ERROR(mac_execve("missing", args, NULL, &label), EINVAL);
    ERROR(mac_execve("missing", NULL, NULL, &label), EFAULT);
    ERROR(mac_execve("missing", args, NULL, NULL), ENOENT);
    pid = fork();
    CHECK(pid >= 0);
    if (!pid) {
        mac_execve("/usr/bin/true", args, NULL, NULL);
        _exit(111);
    }
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    puts("mac probe passed");
    return 0;
}
