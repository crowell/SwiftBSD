// Use the trap directly to observe session changes across libc's login cache.
#include <sys/param.h>
#include <sys/syscall.h>
#include <sys/sysctl.h>
#include <sys/user.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "login line %d (%s), errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)

// A reaped process group's leader cannot lend its PID to a new session.
static int
group_lifetime(void)
{
    int gate[2], hold[2], status;
    CHECK(pipe(gate) == 0);
    pid_t leader = fork();
    CHECK(leader >= 0);
    if (leader == 0) {
        char byte;
        close(gate[1]);
        _exit(read(gate[0], &byte, 1) == 1 ? 0 : 1);
    }
    CHECK(setpgid(leader, leader) == 0);
    CHECK(pipe(hold) == 0);
    pid_t member = fork();
    CHECK(member >= 0);
    if (member == 0) {
        char byte;
        close(gate[0]);
        close(gate[1]);
        close(hold[1]);
        _exit(read(hold[0], &byte, 1) == 0 && getpgrp() == leader ? 0 : 1);
    }
    CHECK(setpgid(member, leader) == 0);
    CHECK(close(gate[0]) == 0 && write(gate[1], "x", 1) == 1);
    CHECK(waitpid(leader, &status, 0) == leader && status == 0);
    pid_t next = fork();
    CHECK(next >= 0);
    if (next == 0)
        _exit(getpid() != leader && setsid() == getpid() ? 0 : 1);
    CHECK(close(gate[1]) == 0 && close(hold[0]) == 0 && close(hold[1]) == 0);
    CHECK(waitpid(next, &status, 0) == next && status == 0);
    CHECK(waitpid(member, &status, 0) == member && status == 0);
    return 0;
}

static int
verify(void)
{
    char login[MAXLOGNAME + 1];
    const char name[] = "0123456789abcdefghijklmnopqrstuv";
    CHECK(sizeof(name) == MAXLOGNAME);
    CHECK(group_lifetime() == 0);
    CHECK(setlogin("first") == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(syscall(SYS_getlogin, login, sizeof(login)) == 0 && !strcmp(login, "first"));
        CHECK(setlogin(name) == 0);
        CHECK(setsid() == getpid());
        CHECK(syscall(SYS_getlogin, login, sizeof(login)) == 0 && !strcmp(login, name));
        CHECK(setlogin("separate") == 0);
        CHECK(setuid(65534) == 0);
        CHECK(syscall(SYS_setlogin, NULL) == -1 && errno == EPERM);
        _exit(0);
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(syscall(SYS_setlogin, NULL) == -1 && errno == EFAULT);
    CHECK(syscall(SYS_setlogin, "0123456789abcdefghijklmnopqrstuvw") == -1 && errno == EINVAL);
    memset(login, 'Z', sizeof(login));
    CHECK(syscall(SYS_getlogin, login, MAXLOGNAME - 1) == -1 && errno == ERANGE);
    CHECK(login[0] == 'Z');
    CHECK(syscall(SYS_getlogin, login, sizeof(login)) == 0 && !memcmp(name, login, sizeof(name)));
    CHECK(login[MAXLOGNAME] == 'Z');
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    struct kinfo_proc kp;
    size_t length = sizeof(kp);
    CHECK(sysctl(mib, 4, &kp, &length, NULL, 0) == 0 && length == sizeof(kp));
    CHECK(!strncmp(kp.ki_login, name, sizeof(kp.ki_login) - 1));
    CHECK(kp.ki_login[sizeof(kp.ki_login) - 1] == 0);
    CHECK(setlogin("") == 0);
    CHECK(syscall(SYS_getlogin, login, 1) == 0 && login[0] == 0);
    return 0;
}

int
main(void)
{
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(setsid() == getpid());
        _exit(verify());
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    puts("login probe passed");
    return 0;
}
