// Run only in disposable guests with root credentials. No network addresses.
#include <sys/param.h>
#include <sys/uio.h>
#include <sys/jail.h>
#include <sys/extattr.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/user.h>
#include <poll.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "jails line %d: %s, errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)
#define KEY(s) {(char *)(s), sizeof(s)}
#define INT(k, v) KEY(k), {&(v), sizeof(v)}
#define STR(k, v) KEY(k), {(v), sizeof(v)}
#define FLAG(k) KEY(k), {NULL, 0}

// Execute the release tools directly. In particular jls and jail use
// libjail's sysctl metadata rather than supplying literal iovec layouts.
static int
run(char *const argv[], const char *first, const char *second)
{
    int fd[2], status;
    if (pipe(fd) < 0) return 0;
    pid_t child = fork();
    if (child == 0) {
        close(fd[0]);
        if (dup2(fd[1], STDOUT_FILENO) < 0) _exit(111);
        close(fd[1]);
        execv(argv[0], argv);
        _exit(112);
    }
    close(fd[1]);
    char buf[1024];
    size_t used = 0;
    ssize_t n;
    while (used < sizeof(buf) - 1 &&
        (n = read(fd[0], buf + used, sizeof(buf) - 1 - used)) > 0)
        used += n;
    close(fd[0]);
    buf[used] = 0;
    if (child < 0 || waitpid(child, &status, 0) != child || status != 0)
        return 0;
    fputs(buf, stdout);
    return strstr(buf, first) && strstr(buf, second);
}

static int
utility_lifecycle(void)
{
    char *create[] = {"/usr/sbin/jail", "-c", "name=tooltest", "path=/",
        "host.hostname=begin", "persist", NULL};
    char *modify[] = {"/usr/sbin/jail", "-m", "name=tooltest",
        "host.hostname=changed", NULL};
    char *execute[] = {"/usr/sbin/jexec", "tooltest", "/bin/hostname", NULL};
    char *remove[] = {"/usr/sbin/jail", "-r", "tooltest", NULL};
    if (!run(create, "", "")) return 0;
    int ok = run(modify, "", "") && run(execute, "changed\n", "");
    if (!run(remove, "", "")) return 0;
    char name[] = "tooltest";
    struct iovec absent[] = {STR("name", name)};
    return ok && jail_get(absent, nitems(absent), 0) == -1 && errno == ENOENT;
}

static int
inside(int mode, int id, int jd, const char *path, int parent)
{
    char buf[256];
    int jailed = 0;
    size_t n = sizeof(jailed);
    if (mode == 0) {
        CHECK(jail_attach(id) == 0);
    } else if (mode == 1) {
        CHECK(jail_attach_jd(jd) == 0);
    } else {
        struct jail j = { .version = JAIL_API_VERSION, .path = (char *)path,
            .hostname = "swift.test", .jailname = "legacy" };
        CHECK(jail(&j) > 0);
    }
    CHECK(sysctlbyname("security.jail.jailed", &jailed, &n, NULL, 0) == 0 && jailed == 1);
    CHECK(gethostname(buf, sizeof(buf)) == 0 && !strcmp(buf, "swift.test"));
    CHECK(getcwd(buf, sizeof(buf)) && !strcmp(buf, "/"));
    CHECK(access("/marker", F_OK) == 0 && access("../../marker", F_OK) == 0);
    CHECK(access("/bin/sh", F_OK) < 0 && errno == ENOENT);
    CHECK(extattr_list_file("/marker", EXTATTR_NAMESPACE_SYSTEM, NULL, 0) == -1 && errno == EPERM);
    CHECK(extattr_set_file("/marker", EXTATTR_NAMESPACE_SYSTEM, "test", "x", 1) == -1 && errno == EPERM);
    CHECK(kill(parent, 0) < 0 && errno == ESRCH);
    CHECK(kill(getpid(), 0) == 0);
    struct kinfo_proc kp;
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    n = sizeof(kp);
    CHECK(sysctl(mib, nitems(mib), &kp, &n, NULL, 0) == 0 && n == sizeof(kp));
    CHECK(kp.ki_jid == 0);
    mib[3] = parent;
    n = sizeof(kp);
    CHECK(sysctl(mib, nitems(mib), &kp, &n, NULL, 0) == -1 && errno == ESRCH);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) _exit(kill(parent, 0) == -1 && errno == ESRCH &&
        access("/marker", F_OK) == 0 && access("/bin/sh", F_OK) == -1 ? 0 : 2);
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    return 0;
}

int
main(void)
{
    char dir[] = "/tmp/jails.XXXXXX", buf[256] = {0}, host[256] = {0};
    int id, jd = -1, persist = -1, parent = getpid(), marker;
    char ident[64];
    size_t size = sizeof(ident);
    const char *stock = getenv("STOCK_FREEBSD_TEST");
    if ((!stock || strcmp(stock, "1") != 0) &&
        (sysctlbyname("kern.ident", ident, &size, NULL, 0) < 0 ||
         size != sizeof("SwiftBSD") || memcmp(ident, "SwiftBSD", size) != 0))
        return 1;
    CHECK(mkdtemp(dir) && chdir(dir) == 0);
    marker = open("marker", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(marker >= 0 && close(marker) == 0 && chdir("/") == 0);
    struct iovec create[] = {STR("name", "swift"), STR("host.hostname", "initial"),
        STR("path", dir), FLAG("persist"), INT("desc", jd)};
    CHECK(jail_set(create, 1, JAIL_CREATE) < 0 && errno == EINVAL);
    CHECK(jail_attach(-1) < 0 && errno == EINVAL);
    CHECK(jail_remove_jd(-1) < 0 && errno == EBADF);
    CHECK(jail_attach_jd(0) < 0 && errno == EINVAL);
    id = jail_set(create, nitems(create), JAIL_CREATE | JAIL_GET_DESC);
    CHECK(id > 0 && jd >= 0);
    CHECK(jail_set(create, nitems(create) - 2, JAIL_CREATE) < 0 && errno == EEXIST);
    struct iovec get[] = {INT("jid", id), STR("name", buf), STR("host.hostname", host),
        INT("persist", persist)};
    CHECK(jail_get(get, nitems(get), 0) == id && !strcmp(buf, "swift"));
    CHECK(!strcmp(host, "initial") && persist == 1);
    struct iovec update[] = {INT("jid", id), STR("host.hostname", "swift.test")};
    CHECK(jail_set(update, nitems(update), JAIL_UPDATE) == id);
    char *query[] = {"/usr/sbin/jls", "-j", "swift", "name", "host.hostname",
        "path", "persist", NULL};
    char *all[] = {"/usr/sbin/jls", NULL};
    CHECK(run(query, "swift swift.test", dir) && run(all, "swift.test", dir));
    int next = 0, actual = 0;
    struct iovec list[] = {INT("lastjid", next), INT("jid", actual), FLAG("name")};
    CHECK(jail_get(list, nitems(list), 0) == id && actual == id);
    CHECK(list[5].iov_len == sizeof("swift"));
    list[5].iov_len = 0;
    next = id;
    CHECK(jail_get(list, nitems(list), 0) < 0 && errno == ENOENT);
    struct iovec bad[] = {INT("jid", id), STR("path", "/")};
    CHECK(jail_set(bad, nitems(bad), JAIL_UPDATE) == -1 && errno == EINVAL);
    struct stat st;
    CHECK(fstat(jd, &st) == 0 && st.st_ino == id && st.st_mode == (S_IFREG | 0700));
    struct pollfd pfd = {.fd = jd, .events = POLLIN};
    CHECK(poll(&pfd, 1, 0) == 0);
    int dupfd = dup(jd);
    CHECK(dupfd >= 0 && close(jd) == 0);
    jd = dupfd;
    struct iovec byfd[] = {INT("desc", jd), STR("host.hostname", host)};
    CHECK(jail_get(byfd, nitems(byfd), JAIL_USE_DESC) == id && !strcmp(host, "swift.test"));
    for (int i = 0; i < 3; i++) {
        int status;
        pid_t child = fork();
        CHECK(child >= 0);
        if (!child) _exit(inside(i, id, jd, dir, parent));
        CHECK(waitpid(child, &status, 0) == child && status == 0);
    }
    // Check the host's view of a live member and force removal while it
    // sleeps. A single inherited pipe synchronizes the observation.
    int ready[2], status;
    CHECK(pipe(ready) == 0);
    pid_t member = fork();
    CHECK(member >= 0);
    if (!member) {
        close(ready[0]);
        if (jail_attach(id) < 0 || write(ready[1], "!", 1) != 1) _exit(123);
        sleep(5);
        _exit(124);
    }
    close(ready[1]);
    CHECK(read(ready[0], buf, 1) == 1 && close(ready[0]) == 0);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, member};
    struct kinfo_proc kp;
    size = sizeof(kp);
    CHECK(sysctl(mib, nitems(mib), &kp, &size, NULL, 0) == 0 && size == sizeof(kp));
    CHECK(kp.ki_jid == id);
    CHECK(jail_remove_jd(jd) == 0);
    CHECK(waitpid(member, &status, 0) == member && WIFSIGNALED(status) &&
        WTERMSIG(status) == SIGKILL);
    pfd.fd = jd;
    CHECK(poll(&pfd, 1, 500) == 1 && (pfd.revents & POLLHUP));
    CHECK(jail_get(byfd, nitems(byfd), JAIL_USE_DESC) == -1 && errno == ENOENT);
    CHECK(close(jd) == 0);
    CHECK(jail_get(get, nitems(get), 0) < 0 && errno == ENOENT);
    id = jail_set(create, nitems(create) - 2, JAIL_CREATE);
    CHECK(id > 0 && jail_remove(id) == 0);
    CHECK(jail_remove(-1) < 0 && errno == EINVAL);

    // An owning description survives dup, then removes its prison when
    // the final reference closes. Reuse of a jid never rebinds an old fd.
    int fixed = 9427;
    struct iovec own[] = {INT("jid", fixed), INT("desc", jd), FLAG("persist")};
    CHECK(jail_set(own, nitems(own), JAIL_CREATE | JAIL_OWN_DESC) == fixed);
    int other = -1;
    struct iovec hold[] = {INT("jid", fixed), INT("desc", other)};
    dupfd = dup(jd);
    CHECK(dupfd >= 0 && close(jd) == 0);
    CHECK(jail_get(hold, nitems(hold), JAIL_GET_DESC) == fixed && other >= 0);
    CHECK(close(dupfd) == 0);
    CHECK(jail_get(hold, 2, 0) == -1 && errno == ENOENT);
    CHECK(jail_set(own, nitems(own), JAIL_CREATE | JAIL_GET_DESC) == fixed);
    CHECK(jail_remove_jd(other) < 0 && errno == ENOENT && close(other) == 0);
    CHECK(close(jd) == 0 && jail_get(hold, 2, 0) == fixed);
    struct iovec drop[] = {INT("jid", fixed), FLAG("nopersist")};
    CHECK(jail_set(drop, nitems(drop), JAIL_UPDATE) == fixed);
    CHECK(jail_get(hold, 2, 0) == -1 && errno == ENOENT);
    CHECK(chdir(dir) == 0 && unlink("marker") == 0 && chdir("/") == 0 && rmdir(dir) == 0);
    CHECK(utility_lifecycle());
    puts("jails probe passed");
    return 0;
}
