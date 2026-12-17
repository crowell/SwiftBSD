// FreeBSD 15.2's RFSPAWN and the libc posix_spawn error handoff.
#include <sys/types.h>
#include <sys/procdesc.h>
#include <sys/shm.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) {                                      \
    fprintf(stderr, "spawn line %d failed (%s), errno %d\n",           \
        __LINE__, #x, errno); return 1;                                \
} } while (0)

#ifdef __amd64__
// amd64's rfork_thread trampoline switches to this stack. The generic
// arm64 wrapper requires a null stack address and uses the caller's stack.
static _Alignas(16) char stack[64 * 1024];
#define TOP (stack + sizeof(stack))
#else
#define TOP NULL
#endif

static volatile sig_atomic_t marker, observed;
static int segment;
static char * volatile view;
static int file;
extern char **environ;

static void
caught(int sig)
{
    (void)sig;
    observed = marker;
}

static int
child(void *arg)
{
    struct sigaction sa;
    if (sigaction(SIGUSR1, NULL, &sa) != 0 || sa.sa_handler != SIG_DFL ||
        sigaction(SIGUSR2, NULL, &sa) != 0 || sa.sa_handler != SIG_IGN)
        return 11;
    // This mapping belongs to the shared address space. It must outlive
    // the child, even when the parent's pending signal is then delivered.
    if (arg == NULL) {
        view = shmat(segment, NULL, 0);
        if (view == (void *)-1)
            return 13;
        view[0] = 'F';
        if (kill(getppid(), SIGUSR1) != 0)
            return 14;
    }
    if (close(file) != 0 || usleep(10000) != 0)
        return 12;
    marker = 17;
    if (arg != NULL)
        kill(getpid(), SIGKILL);
    return 23;
}

int
main(void)
{
    int status, pfd, fds[2];
    pid_t pid;
    struct sigaction sa;
    posix_spawn_file_actions_t actions;
    char ch;
    char *args[] = {"sh", "-c", "printf Y; exit 31", NULL};

    CHECK(rfork(RFSPAWN | RFPROC) == -1 && errno == EINVAL);
    file = open("/bin/sh", O_RDONLY);
    CHECK(file >= 0 && signal(SIGUSR1, caught) != SIG_ERR);
    CHECK(signal(SIGUSR2, SIG_IGN) != SIG_ERR);
    segment = shmget(IPC_PRIVATE, 4096, 0600);
    CHECK(segment >= 0);
    pid = rfork_thread(RFSPAWN, TOP, child, NULL);
    CHECK(pid > 0 && marker == 17);
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 23);
    CHECK(fcntl(file, F_GETFD) == 0 && observed == 17);
    CHECK(view != NULL && view != (void *)-1 && view[0] == 'F');
    CHECK(shmctl(segment, IPC_RMID, NULL) == 0);
    CHECK(sigaction(SIGUSR1, NULL, &sa) == 0 && sa.sa_handler == caught);

    marker = 0;
    pid = pdrfork_thread(&pfd, PD_CLOEXEC, RFSPAWN, TOP, child, &file);
    CHECK(pid > 0 && marker == 17 && (fcntl(pfd, F_GETFD) & FD_CLOEXEC));
    CHECK(waitpid(pid, &status, 0) == pid && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
    CHECK(close(pfd) == 0 && close(file) == 0);

    // libc publishes the child's exec errno in the calling thread's stack.
    CHECK(posix_spawn(&pid, "/tmp/no-such-spawn-image", NULL, NULL, args, environ) == ENOENT);
    CHECK(pipe(fds) == 0 && posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO) == 0);
    CHECK(posix_spawn_file_actions_addclose(&actions, fds[0]) == 0);
    CHECK(posix_spawn(&pid, "/bin/sh", &actions, NULL, args, environ) == 0);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0 && close(fds[1]) == 0);
    CHECK(read(fds[0], &ch, 1) == 1 && ch == 'Y' && close(fds[0]) == 0);
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 31);
    CHECK(view[0] == 'F' && shmdt(view) == 0);
    puts("spawn probe passed");
    return 0;
}
