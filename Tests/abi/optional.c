// Optional slots in unmodified FreeBSD 15.2 GENERIC, without external
// filesystem modules, the REGRESSION option or kern.racct.enable.
#include <sys/types.h>
#include <sys/syscall.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

#define ABSENT(name, ...) do { \
    errno = 0; \
    int rc = syscall(SYS_##name, __VA_ARGS__); \
    if (rc != -1 || errno != ENOSYS) { \
        fprintf(stderr, #name " returned %d, errno %d\n", rc, errno); \
        return 1; \
    } \
} while (0)

int
main(void)
{
    if (signal(SIGSYS, SIG_IGN) == SIG_ERR || setuid(65534) < 0) {
        perror("optional setup");
        return 1;
    }
    ABSENT(__setugid, -1);
    ABSENT(nnpfs_syscall, -1, NULL, -1, NULL, 0);
    ABSENT(afs3_syscall, -1L, 0L, 0L, 0L, 0L, 0L, 0L);
    ABSENT(rctl_get_racct, NULL, 0UL, NULL, 0UL);
    ABSENT(rctl_get_rules, NULL, 0UL, NULL, 0UL);
    ABSENT(rctl_get_limits, NULL, 0UL, NULL, 0UL);
    ABSENT(rctl_add_rule, NULL, 0UL, NULL, 0UL);
    ABSENT(rctl_remove_rule, NULL, 0UL, NULL, 0UL);
    puts("optional probe passed");
    return 0;
}
