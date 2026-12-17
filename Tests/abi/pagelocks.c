// FreeBSD page wiring, accounting and inheritance.
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <aio.h>
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "pagelocks line %d failed (%s), errno %d\n",    \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static rlim_t
wired(void)
{
    rlim_t value;
    return (getrlimitusage(RLIMIT_MEMLOCK, 0, &value) == 0 ? value : -1);
}

int
main(int argc, char **argv)
{
    rlim_t page = getpagesize();
    struct rlimit lim;
    CHECK(getrlimit(RLIMIT_MEMLOCK, &lim) == 0 && lim.rlim_cur >= 2 * page);
    if (argc > 1) {
        // Both existing locks and MCL_FUTURE must be cleared by exec.
        CHECK(wired() == 0);
        CHECK(mmap(NULL, page, PROT_READ, MAP_ANON | MAP_PRIVATE, -1, 0) != MAP_FAILED);
        CHECK(wired() == 0);
        return 0;
    }
    CHECK(munlockall() == 0 && wired() == 0);
    CHECK(mlockall(0) == -1 && errno == EINVAL);
    int flags = MAP_ANON | MAP_PRIVATE;
    char *p = mmap(NULL, 4 * page, PROT_READ | PROT_WRITE, flags, -1, 0);
    CHECK(p != MAP_FAILED);
    CHECK(mlock(p + page - 1, 2) == 0 && wired() == 2 * page);
    CHECK(msync(p, page, MS_INVALIDATE) == -1 && errno == EBUSY);
    p[0] = 'a';
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        p[0] = 'b';
        _exit(wired() == 0 ? 0 : 1);
    }
    int status;
    CHECK(waitpid(pid, &status, 0) == pid && status == 0 && p[0] == 'a');
    CHECK(wired() == 2 * page);
    CHECK(munlock(p + page, page) == 0 && wired() == page);
    CHECK(munlockall() == 0 && wired() == 0);

    struct aiocb cb = {.aio_buf = p, .aio_nbytes = page,
        .aio_sigevent.sigev_notify = SIGEV_NONE};
    const struct aiocb *list[] = {&cb};
    CHECK(aio_mlock(&cb) == 0 && aio_suspend(list, 1, NULL) == 0);
    CHECK(aio_error(&cb) == 0 && aio_return(&cb) == 0 && wired() == page);
    CHECK(munlock(p, page) == 0 && wired() == 0);

    struct rlimit small = {page, lim.rlim_max};
    CHECK(setrlimit(RLIMIT_MEMLOCK, &small) == 0);
    CHECK(mlock(p, 2 * page) == -1 && errno == ENOMEM && wired() == 0);
    CHECK(mlockall(MCL_CURRENT) == -1 && errno == ENOMEM && wired() == 0);
    CHECK(setrlimit(RLIMIT_MEMLOCK, &lim) == 0);
    CHECK(mlockall(MCL_FUTURE) == 0);
    char *q = mmap(NULL, page, PROT_READ | PROT_WRITE, flags, -1, 0);
    CHECK(q != MAP_FAILED && wired() == page);
    CHECK(munmap(q, page) == 0 && wired() == 0);
    pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        q = mmap(NULL, page, PROT_READ | PROT_WRITE, flags, -1, 0);
        CHECK(q != MAP_FAILED && wired() == 0);
        CHECK(mlock(q, page) == 0 && mlockall(MCL_FUTURE) == 0);
        execl(argv[0], argv[0], "exec", (char *)NULL);
        _exit(1);
    }
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(munlockall() == 0);
    CHECK(munmap(p, 4 * page) == 0);
    puts("pagelocks probe passed");
    return 0;
}
