// Give top(1) one busy thread and one sleeping thread in the same process.
// The controller stops the process after sampling. Bound its life if detached.
#include <sys/param.h>
#include <sys/cpuset.h>
#include <err.h>
#include <pthread.h>
#include <pthread_np.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

static void *
burn(void *unused)
{
    cpuset_t mask;
    CPU_ZERO(&mask);
    CPU_SET(1, &mask);
    if (cpuset_setaffinity(CPU_LEVEL_WHICH, CPU_WHICH_TID, -1, sizeof(mask), &mask) != 0)
        err(1, "pin worker");
    pthread_set_name_np(pthread_self(), "burn");
    printf("worker-ready %d\n", getpid());
    fflush(stdout);
    volatile uint64_t value = 1;
    for (;;)
        value = value * 6364136223846793005ULL + 1;
}

int
main(void)
{
    pthread_t thread;
    alarm(120);
    pthread_set_name_np(pthread_self(), "wait");
    int error = pthread_create(&thread, NULL, burn, NULL);
    if (error)
        errc(1, error, "create worker");
    pthread_join(thread, NULL);
    return 1;
}
