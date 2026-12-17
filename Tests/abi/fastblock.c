#include <sys/syscall.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "fastblock line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)

static volatile uint32_t word;
static volatile sig_atomic_t caught;
static void notice(int sig) { if (sig == SIGUSR1) ++caught; }
static int fast(int cmd, volatile void *p) {
    return syscall(SYS_sigfastblock, cmd, p);
}

int main(void) {
    CHECK(signal(SIGUSR1, notice) != SIG_ERR);
    CHECK(fast(0, NULL) == -1 && errno == EINVAL);
    // The runtime linker may have registered its own word.
    CHECK(fast(3, NULL) == 0 || errno == EINVAL);
    CHECK(fast(2, NULL) == -1 && errno == EINVAL);
    CHECK(fast(3, NULL) == -1 && errno == EINVAL);
    CHECK(fast(1, (void *)1) == -1 && errno == EINVAL);
    CHECK(fast(1, &word) == 0);
    CHECK(fast(1, &word) == -1 && errno == EBUSY);
    CHECK(fast(2, NULL) == -1 && errno == EBUSY);
    word = 0x20;
    CHECK(kill(getpid(), SIGUSR1) == 0);
    CHECK(caught == 0 && word == 0x21);
    CHECK(fast(3, NULL) == -1 && errno == EBUSY);
    word -= 0x10;
    CHECK(fast(2, NULL) == -1 && errno == EBUSY);
    word -= 0x10;
    CHECK(fast(2, NULL) == 0 && word == 0 && caught == 1);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) _exit(fast(3, NULL) == 0 ? 0 : 1);
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(fast(3, NULL) == 0);
    CHECK(kill(getpid(), SIGUSR1) == 0 && caught == 2);
    puts("fastblock probe passed");
    return 0;
}
