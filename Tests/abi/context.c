// Exercise the unmodified FreeBSD libc and libsys context routines.
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <ucontext.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "context line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        exit(1);                                                        \
    }                                                                   \
} while (0)

static ucontext_t caller, worker, checkpoint;
static unsigned char storage[65536];
static volatile sig_atomic_t stage;
static _Thread_local volatile int thread_value = 51;

static void
check_mask(int blocked)
{
    sigset_t mask;
    CHECK(sigprocmask(SIG_BLOCK, NULL, &mask) == 0);
    CHECK(sigismember(&mask, SIGUSR1) == blocked);
    CHECK(sigismember(&mask, SIGKILL) == 0);
}

static void
run(uint64_t a, uint64_t b)
{
    int local = 0;
    uintptr_t here = (uintptr_t)&local;

    CHECK(here >= (uintptr_t)storage && here < (uintptr_t)(storage + sizeof(storage)));
    CHECK(a == 25 && b == 17 && stage == 1 && thread_value == 51);
    check_mask(1);
    stage = 2;
    thread_value = 52;
    CHECK(swapcontext(&worker, &caller) == 0);
    CHECK(stage == 3 && thread_value == 53);
    check_mask(1);
    stage = 4;
    // libc resumes caller using the uc_link preserved by swapcontext.
}

int
main(void)
{
    sigset_t set;
    sigemptyset(&set);
    sigaddset(&set, SIGUSR1);
    CHECK(sigprocmask(SIG_UNBLOCK, &set, NULL) == 0);

    CHECK(getcontext(&checkpoint) == 0);
    if (stage == 0) {
        stage = 1;
        CHECK(sigprocmask(SIG_BLOCK, &set, NULL) == 0);
        check_mask(1);
        setcontext(&checkpoint);
        CHECK(0);
    }
    check_mask(0);
    worker.uc_link = &caller;
    worker.uc_stack.ss_sp = storage;
    worker.uc_stack.ss_size = sizeof(storage);
    CHECK(getcontext(&worker) == 0);
    CHECK(worker.uc_link == &caller && worker.uc_stack.ss_sp == storage);
    CHECK(worker.uc_stack.ss_size == sizeof(storage));
    sigaddset(&worker.uc_sigmask, SIGUSR1);
    sigaddset(&worker.uc_sigmask, SIGKILL);
    makecontext(&worker, (void (*)(void))run, 2, (uint64_t)25, (uint64_t)17);
    CHECK(swapcontext(&caller, &worker) == 0);
    CHECK(stage == 2 && thread_value == 52 && worker.uc_link == &caller);
    check_mask(0);
    stage = 3;
    thread_value = 53;
    CHECK(swapcontext(&caller, &worker) == 0);
    CHECK(stage == 4);
    check_mask(0);
    puts("context probe passed");
    return 0;
}
