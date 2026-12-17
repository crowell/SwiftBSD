// Run only in disposable guests with root credentials. No network addresses.
#include <sys/param.h>
#include <sys/uio.h>
#include <sys/jail.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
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
    CHECK(kill(parent, 0) < 0 && errno == ESRCH);
    CHECK(kill(getpid(), 0) == 0);
    return 0;
}

int
main(void)
{
    char dir[] = "/tmp/jails.XXXXXX", buf[256] = {0}, host[256] = {0};
    int id, jd = -1, persist = -1, parent = getpid(), marker;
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
    CHECK(jail_remove_jd(jd) == 0 && close(jd) == 0);
    CHECK(jail_get(get, nitems(get), 0) < 0 && errno == ENOENT);
    id = jail_set(create, nitems(create) - 2, JAIL_CREATE);
    CHECK(id > 0 && jail_remove(id) == 0);
    CHECK(jail_remove(-1) < 0 && errno == EINVAL);
    CHECK(chdir(dir) == 0 && unlink("marker") == 0 && chdir("/") == 0 && rmdir(dir) == 0);
    puts("jails probe passed");
    return 0;
}
