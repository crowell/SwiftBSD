// FreeBSD 15.2 libc formatting and per-thread extended error registration.
#include <sys/exterrvar.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <errno.h>
#include <exterr.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "exterr line %d failed (%s), errno %d\n",        \
            __LINE__, #test, errno);                                    \
        exit(1);                                                        \
    }                                                                   \
} while (0)

static struct uexterror main_record = { .ver = UEXTERROR_VER };
static struct uexterror peer_record = { .ver = UEXTERROR_VER };

static void
invalid_mapping(void)
{
    CHECK(mmap(NULL, 0, PROT_MAX(PROT_READ) | PROT_WRITE, 0, -1, 0) == MAP_FAILED &&
        errno == ENOTSUP);
}

static void *
worker(void *unused)
{
    char byte;
    int fd = open("/etc/passwd", O_RDONLY);
    CHECK(fd >= 0);
    CHECK(exterrctl(EXTERRCTL_ENABLE, EXTERRCTLF_FORCE, &peer_record) == 0);
    CHECK(pread(fd, &byte, 1, -1) == -1 && errno == EINVAL);
    CHECK(peer_record.error == EINVAL && peer_record.cat == EXTERR_CAT_GENIO);
    CHECK(strcmp(peer_record.msg, "neg offset") == 0);
    CHECK(exterrctl(EXTERRCTL_DISABLE, 0, NULL) == 0);
    CHECK(close(fd) == 0);
    return NULL;
}

int
main(void)
{
    char text[UEXTERROR_MAXLEN];
    struct uexterror wrong = { .ver = UEXTERROR_VER + 1 };
    int status;
    pthread_t thread;

    // The libc/libthr constructors register their own buffer.
    invalid_mapping();
    CHECK(uexterr_gettext(text, sizeof(text)) == 0 && strstr(text, " is not subset of ") != NULL);
    CHECK(exterrctl(EXTERRCTL_UD, 0, NULL) == -1 && errno == EINVAL);
    CHECK(uexterr_gettext(text, sizeof(text)) == 0 && text[0] == '\0');
    CHECK(exterrctl(EXTERRCTL_ENABLE, 0, &main_record) == -1 && errno == EBUSY);
    CHECK(exterrctl(EXTERRCTL_ENABLE, 2, &main_record) == -1 && errno == EINVAL);
    CHECK(exterrctl(EXTERRCTL_ENABLE, EXTERRCTLF_FORCE, &wrong) == -1 && errno == EINVAL);
    CHECK(exterrctl(EXTERRCTL_DISABLE, 0, NULL) == -1 && errno == EINVAL);
    CHECK(exterrctl(EXTERRCTL_ENABLE, 0, NULL) == -1 && errno == EFAULT);
    CHECK(exterrctl(EXTERRCTL_ENABLE, 0, &main_record) == 0);
    // Misaligned MAP_FIXED takes precedence over a bad file descriptor.
    CHECK(mmap((void *)0x1003, 4096, PROT_READ, MAP_FIXED | MAP_PRIVATE,
        -1, 1) == MAP_FAILED && errno == EINVAL);
    CHECK(main_record.error == EINVAL && main_record.cat == EXTERR_CAT_MMAP);
    CHECK(main_record.p1 == 0x1002 && main_record.p2 == 4096);
    invalid_mapping();
    CHECK(main_record.ver == UEXTERROR_VER && main_record.error == ENOTSUP);
    CHECK(main_record.cat == EXTERR_CAT_MMAP && main_record.src_line != 0);
    CHECK(main_record.p1 == PROT_WRITE && main_record.p2 == PROT_READ);
    CHECK(main_record.flags == 0 && main_record.rsrv0 == 0 && main_record.rsrv1[3] == 0);
    CHECK(getpid() > 0 && main_record.error == ENOTSUP);
    CHECK(exterrctl(EXTERRCTL_UD, 0, NULL) == -1 && errno == EINVAL);
    CHECK(main_record.error == 0 && main_record.cat == EXTERR_CAT_MMAP);

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        invalid_mapping();
        _exit(main_record.error == ENOTSUP ? 0 : 2);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0 && main_record.error == 0);
    CHECK(pthread_create(&thread, NULL, worker, NULL) == 0);
    CHECK(pthread_join(thread, NULL) == 0);
    invalid_mapping();
    CHECK(main_record.error == ENOTSUP && peer_record.error == EINVAL);
    CHECK(exterrctl(EXTERRCTL_DISABLE, 0, NULL) == 0);
    CHECK(exterrctl(EXTERRCTL_UD, 0, NULL) == -1 && errno == EINVAL);
    CHECK(main_record.error == ENOTSUP);

    // Registration copies in only the ABI version. If copyout later fails,
    // the kernel must signal the offending thread instead of writing through.
    child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        struct uexterror *readonly = mmap(NULL, 4096, PROT_READ | PROT_WRITE,
            MAP_PRIVATE | MAP_ANON, -1, 0);
        if (readonly == MAP_FAILED)
            _exit(3);
        readonly->ver = UEXTERROR_VER;
        if (mprotect(readonly, 4096, PROT_READ) != 0 ||
            exterrctl(EXTERRCTL_ENABLE, EXTERRCTLF_FORCE, readonly) != 0)
            _exit(4);
        invalid_mapping();
        _exit(5);
    }
    CHECK(waitpid(child, &status, 0) == child && WIFSIGNALED(status) && WTERMSIG(status) == SIGSEGV);
    puts("exterr probe passed");
    return 0;
}
