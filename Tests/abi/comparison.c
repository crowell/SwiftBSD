// File description identity, file object identity and nonreturning abort2.
#include <sys/types.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "comparison line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)

int main(void) {
    pid_t me = getpid();
    int a = open("/bin/sh", O_RDONLY), b = dup(a), c = open("/bin/sh", O_RDONLY);
    CHECK(a >= 0 && b >= 0 && c >= 0);
    CHECK(kcmp(me, me, KCMP_FILE, a, b) == 0);
    CHECK(kcmp(me, me, KCMP_FILEOBJ, a, c) == 0);
    int ab = kcmp(me, me, KCMP_FILE, a, c);
    int ba = kcmp(me, me, KCMP_FILE, c, a);
    CHECK(ab > 0 && ba > 0 && ab + ba == 3);
    CHECK(kcmp(me, me, KCMP_FILES, 0, 0) == 0);
    CHECK(kcmp(me, me, KCMP_VM, 0, 0) == 0);
    CHECK(kcmp(me, me, KCMP_SIGHAND, 0, 0) == 0);
    CHECK(kcmp(me, me, 99, 0, 0) == -1 && errno == EINVAL);
    CHECK(kcmp(me, me, KCMP_FILE, -1, a) == -1 && errno == EBADF);
    CHECK(kcmp(me, 999999, KCMP_VM, 0, 0) == -1 && errno == ESRCH);
    int fd[2], status;
    CHECK(pipe(fd) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        char ch;
        close(fd[1]);
        if (read(fd[0], &ch, 1) != 1) _exit(3);
        void *data[1] = { &ch };
        signal(SIGABRT, SIG_IGN);
        abort2("comparison", 1, data);
    }
    close(fd[0]);
    CHECK(kcmp(me, child, KCMP_FILE, a, b) == 0);
    CHECK(kcmp(me, child, KCMP_VM, 0, 0) > 0);
    CHECK(kcmp(me, child, KCMP_FILES, 0, 0) > 0);
    CHECK(kcmp(me, child, KCMP_SIGHAND, 0, 0) > 0);
    CHECK(write(fd[1], "x", 1) == 1);
    CHECK(waitpid(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGABRT);
    for (int i = 0; i < 3; ++i) {
        child = fork();
        CHECK(child >= 0);
        if (!child) {
            if (i == 0) abort2("bad count", 17, NULL);
            if (i == 1) abort2("bad array", 1, NULL);
            abort2((char *)(uintptr_t)1, 0, NULL);
        }
        CHECK(waitpid(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    }
    puts("comparison probe passed");
    return 0;
}
