// A raw thread started at a FreeBSD libc makecontext entry.
#include <sys/types.h>
#include <sys/thr.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <ucontext.h>

static ucontext_t ctx;
static unsigned char stack[65536];
static long child, observed, done;
static int result;

static void
start(uint64_t value)
{
    uintptr_t here = (uintptr_t)&value;
    if (here >= (uintptr_t)stack && here < (uintptr_t)(stack + sizeof(stack)) &&
        thr_self(&observed) == 0 && observed == child && value == 12345)
        result = 1;
    thr_exit(&done);
}

int
main(void)
{
    long parent;
    if (thr_self(&parent) || getcontext(&ctx))
        return 1;
    ctx.uc_link = NULL;
    ctx.uc_stack.ss_sp = stack;
    ctx.uc_stack.ss_size = sizeof(stack);
    makecontext(&ctx, (void (*)(void))start, 1, (uint64_t)12345);
    if (thr_create(&ctx, &child, 0) != 0) {
        perror("thr_create");
        return 1;
    }
    while (__atomic_load_n(&done, __ATOMIC_ACQUIRE) == 0)
        sched_yield();
    if (!result || child == parent || child == 0 || done != 1)
        return 1;
    puts("thrcreate probe passed");
    return 0;
}
