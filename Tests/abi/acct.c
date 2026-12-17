// Process accounting is global. Only opt in inside disposable test guests.
#include <sys/types.h>
#include <sys/acct.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "acct line %d: %s, errno %d\n", __LINE__, #expr, errno); \
    goto done; \
} } while (0)

static int
run_child(int action)
{
    int status;
    pid_t pid = fork();
    if (pid == 0) {
        if (action == 1) {
            execl("/usr/bin/true", "true", (char *)NULL);
            _exit(111);
        }
        if (action == 2)
            _exit(setuid(65534) == 0 && acct(NULL) == -1 && errno == EPERM ? 0 : 112);
        if (action == 3)
            kill(getpid(), SIGKILL);
        _exit(0);
    }
    return pid > 0 && waitpid(pid, &status, 0) == pid &&
        (action == 3 ? WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL : status == 0);
}

static int
lastcomm(void)
{
    int fds[2], status;
    if (pipe(fds) != 0)
        return 0;
    pid_t child = fork();
    if (child == 0) {
        close(fds[0]);
        if (dup2(fds[1], STDOUT_FILENO) == -1)
            _exit(113);
        close(fds[1]);
        execl("/usr/bin/lastcomm", "lastcomm", "-f", "log", "-e", "true", (char *)NULL);
        _exit(114);
    }
    close(fds[1]);
    char out[256];
    ssize_t len = read(fds[0], out, sizeof(out) - 1);
    close(fds[0]);
    if (child < 0 || waitpid(child, &status, 0) != child || status != 0 || len <= 0)
        return 0;
    out[len] = 0;
    fputs(out, stdout);
    return !strncmp(out, "true ", 5) && strstr(out, " es") != NULL;
}

int
main(void)
{
    char ident[64], dir[] = "/tmp/acct.XXXXXX";
    size_t len = sizeof(ident);
    const char *stock = getenv("STOCK_FREEBSD_TEST");
    if ((!stock || strcmp(stock, "1") != 0) &&
        (sysctlbyname("kern.ident", ident, &len, NULL, 0) < 0 ||
         len != sizeof("SwiftBSD") || memcmp(ident, "SwiftBSD", len) != 0))
        return 1;
    int ok = 0, enabled = 0;
    struct stat st;
    struct acctv3 row[3];
    _Static_assert(sizeof(struct acctv3) == 80, "LP64 accounting record");
    if (!mkdtemp(dir) || chdir(dir) != 0)
        return 1;
    CHECK(acct(NULL) == 0);
    CHECK(acct("missing") == -1 && errno == ENOENT);
    CHECK(acct(".") == -1 && errno == EISDIR);
    CHECK(acct("/dev/null") == -1 && errno == EACCES);
    int f = open("start", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(f >= 0 && close(f) == 0);
    CHECK(acct("start") == 0);
    enabled = 1;
    CHECK(rename("start", "log") == 0 && run_child(1));
    CHECK(acct("missing") == -1 && errno == ENOENT);
    CHECK(run_child(2));
    CHECK(acct("log") == 0 && run_child(3));
    f = open("other", O_CREAT | O_EXCL | O_RDONLY, 0600);
    CHECK(f >= 0 && acct("other") == 0 && unlink("other") == 0);
    CHECK(run_child(0) && fstat(f, &st) == 0 && st.st_size == sizeof(row[0]));
    CHECK(acct(NULL) == 0);
    enabled = 0;
    CHECK(run_child(0) && fstat(f, &st) == 0 && st.st_size == sizeof(row[0]));
    CHECK(close(f) == 0);
    f = open("log", O_RDONLY);
    CHECK(f >= 0 && fstat(f, &st) == 0 && st.st_size == sizeof(row));
    CHECK(read(f, row, sizeof(row)) == sizeof(row) && close(f) == 0);
    for (int i = 0; i < 3; ++i) {
        CHECK(!row[i].ac_zero && row[i].ac_version == 3 && (row[i].ac_flagx & ANVER));
        CHECK(row[i].ac_len == sizeof(row[i]) && row[i].ac_len2 == sizeof(row[i]));
        CHECK(row[i].ac_etime > 0 && row[i].ac_btime > 0 && row[i].ac_gid == getgid());
    }
    CHECK(!strcmp(row[0].ac_comm, "true") && !(row[0].ac_flagx & AFORK));
    CHECK(row[0].ac_uid == getuid() && row[1].ac_uid == 65534 && (row[1].ac_flagx & AFORK));
    CHECK(row[2].ac_flagx & AXSIG);
    CHECK(lastcomm());
    ok = 1;
    puts("acct probe passed");
done:
    if (enabled) acct(NULL);
    unlink("start");
    unlink("log");
    unlink("other");
    chdir("/");
    rmdir(dir);
    return !ok;
}
