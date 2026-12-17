// FreeBSD 15.2 signal-stack ABI, including a nested SA_ONSTACK delivery.
#include <sys/wait.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <ucontext.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "altstack line %d failed (%s), errno %d\n",     \
            __LINE__, #test, errno);                                    \
        exit(1);                                                        \
    }                                                                   \
} while (0)

static char first[SIGSTKSZ + 3], second[SIGSTKSZ + 3];
static volatile sig_atomic_t stage;

static void
handle(int sig, siginfo_t *info, void *context)
{
    stack_t now, disable = { .ss_flags = SS_DISABLE };
    const ucontext_t *uc = context;
    uintptr_t local = (uintptr_t)&now;
    int nested = sig == SIGUSR2;

    if (info->si_signo != sig || sigaltstack(NULL, &now) != 0 ||
        now.ss_flags != SS_ONSTACK || local < (uintptr_t)now.ss_sp ||
        local >= (uintptr_t)now.ss_sp + now.ss_size ||
        uc->uc_stack.ss_sp != now.ss_sp || uc->uc_stack.ss_size != now.ss_size ||
        uc->uc_stack.ss_flags != (nested ? SS_ONSTACK : 0))
        _exit(21);
#ifdef __amd64__
    if (uc->uc_mcontext.mc_onstack != nested)
        _exit(22);
#endif
    if (sigaltstack(&disable, NULL) != -1 || errno != EPERM)
        _exit(23);
    if (nested) {
        if (stage != 1)
            _exit(24);
        stage = 2;
    } else {
        stage = 1;
        if (pthread_kill(pthread_self(), SIGUSR2) != 0 || stage != 2)
            _exit(25);
        stage = 3;
    }
}

static void
exercise(void *base)
{
    stack_t seen;
    // Thread-directed delivery is essential when a second pthread is alive.
    stage = 0;
    sigset_t prev, set;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    CHECK(pthread_sigmask(SIG_BLOCK, &set, &prev) == 0);
    CHECK(pthread_kill(pthread_self(), SIGUSR1) == 0);
    sigdelset(&prev, SIGUSR1);
    sigdelset(&prev, SIGUSR2);
    while (!stage)
        sigsuspend(&prev);
    CHECK(pthread_sigmask(SIG_SETMASK, &prev, NULL) == 0);
    CHECK(stage == 3);
    CHECK(sigaltstack(NULL, &seen) == 0 && seen.ss_flags == 0 &&
        seen.ss_sp == base && seen.ss_size == SIGSTKSZ);
}

static void *
worker(void *unused)
{
    stack_t seen, stack = { .ss_sp = second + 3, .ss_size = SIGSTKSZ };
    CHECK(sigaltstack(NULL, &seen) == 0 && seen.ss_flags == SS_DISABLE);
    CHECK(sigaltstack(&stack, NULL) == 0);
    exercise(stack.ss_sp);
    return NULL;
}

int
main(int argc, char **argv)
{
    stack_t seen, stack = { .ss_sp = first + 3, .ss_size = MINSIGSTKSZ - 1 };
    struct sigaction action = { .sa_sigaction = handle, .sa_flags = SA_ONSTACK | SA_SIGINFO };
    pthread_t thread;
    int status;

    CHECK(sigaltstack(NULL, &seen) == 0 && seen.ss_flags == SS_DISABLE);
    if (argc > 1)
        return 0; // exec discarded the parent's stack
    CHECK(sigaltstack(&stack, NULL) == -1 && errno == ENOMEM);
    stack.ss_size = SIGSTKSZ;
    stack.ss_flags = SS_ONSTACK;
    CHECK(sigaltstack(&stack, NULL) == -1 && errno == EINVAL);
    stack.ss_flags = 0;
    CHECK(sigaltstack(&stack, &seen) == 0 && seen.ss_flags == SS_DISABLE);
    sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1, &action, NULL) == 0);
    CHECK(sigaction(SIGUSR2, &action, NULL) == 0);
    exercise(stack.ss_sp);

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(sigaltstack(NULL, &seen) == 0 && seen.ss_sp == stack.ss_sp && seen.ss_flags == 0);
        execl(argv[0], argv[0], "exec", (char *)NULL);
        _exit(26);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(pthread_create(&thread, NULL, worker, NULL) == 0);
    CHECK(pthread_join(thread, NULL) == 0);
    exercise(stack.ss_sp);
    stack.ss_flags = SS_DISABLE;
    CHECK(sigaltstack(&stack, &seen) == 0 && seen.ss_flags == 0 && seen.ss_sp == stack.ss_sp);
    CHECK(sigaltstack(NULL, &seen) == 0 && seen.ss_flags == SS_DISABLE);
    puts("altstack probe passed");
    return 0;
}
