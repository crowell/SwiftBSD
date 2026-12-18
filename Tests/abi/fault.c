// FreeBSD signal handling on an ordinary permission fault. The signal
// runs on an alternate stack and sigreturn retries the interrupted store.
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

static char stack[SIGSTKSZ];
static volatile sig_atomic_t seen;
static volatile unsigned char *page;

static void
recover(int signo, siginfo_t *si, void *context)
{
    uintptr_t sp = (uintptr_t)&signo;

    if (signo != SIGSEGV || si->si_signo != signo || !context ||
        si->si_addr != page + 19 || si->si_code != SEGV_ACCERR ||
        sp < (uintptr_t)stack || sp >= (uintptr_t)(stack + sizeof(stack)) ||
        seen || mprotect((void *)page, 4096, PROT_WRITE) != 0)
        _exit(2);
    seen = 1;
}

int
main(void)
{
    stack_t alt = {.ss_sp = stack, .ss_size = sizeof(stack)};
    struct sigaction action = {.sa_sigaction = recover, .sa_flags = SA_ONSTACK | SA_SIGINFO};
    struct rusage before, after;
    int status;

    page = mmap(NULL, 4096, PROT_READ, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (page == MAP_FAILED || sigaltstack(&alt, NULL) || sigemptyset(&action.sa_mask) ||
        sigaction(SIGSEGV, &action, NULL) || getrusage(RUSAGE_THREAD, &before))
        return 1;
    page[19] = 42;
    if (seen != 1 || page[19] != 42 || mprotect((void *)page, 4096, PROT_READ))
        return 3;
    if (getrusage(RUSAGE_THREAD, &after) || after.ru_nsignals != before.ru_nsignals + 1)
        return 7;
    pid_t child = fork();
    if (child == 0) {
        if (signal(SIGSEGV, SIG_DFL) == SIG_ERR)
            _exit(4);
        page[19] = 7;
        _exit(5);
    }
    if (child < 0 || wait4(child, &status, 0, &after) != child || after.ru_nsignals != 0 ||
        !WIFSIGNALED(status) || WTERMSIG(status) != SIGSEGV ||
        page[19] != 42 || munmap((void *)page, 4096))
        return 6;
    puts("fault probe passed");
    return 0;
}
