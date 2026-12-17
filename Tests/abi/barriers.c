// FreeBSD 15.2 membarrier registrations are shared by threads and cleared
// across fork and exec. Run all commands on an actual single-CPU guest.
#include <sys/types.h>
#include <sys/membarrier.h>
#include <sys/wait.h>
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "barriers line %d (%s) errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)

int
main(int argc, char **argv)
{
    int get = MEMBARRIER_CMD_GET_REGISTRATIONS;
    CHECK(membarrier(get, 0, 0) == 0);
    if (argc > 1) {
        puts("barriers probe passed");
        return 0;
    }
    CHECK(membarrier(MEMBARRIER_CMD_QUERY, 0, 0) == 0x27f);
    CHECK(membarrier(MEMBARRIER_CMD_QUERY, 1, 0) == -1 && errno == EINVAL);
    CHECK(membarrier(MEMBARRIER_CMD_PRIVATE_EXPEDITED_RSEQ, 0, 0) == -1 && errno == EINVAL);
    CHECK(membarrier(MEMBARRIER_CMD_GLOBAL, 0, -1) == 0);
    int mask = 0;
    for (int command = 2; command <= 32; command *= 4) {
        CHECK(membarrier(command, 0, 0) == -1 && errno == EPERM);
        CHECK(membarrier(command * 2, 0, 0) == 0);
        CHECK(membarrier(command * 2, 0, 0) == 0);
        mask |= command * 2;
        CHECK(membarrier(get, 0, 0) == mask && membarrier(command, 0, 0) == 0);
    }
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child)
        _exit(membarrier(get, 0, 0) != 0);
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(membarrier(get, 0, 0) == mask);
    execl(argv[0], argv[0], "exec", (char *)0);
    return 1;
}
