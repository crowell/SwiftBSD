// Use only a disposable, previously absent variable in the kernel environment.
// Never print a dump or modify boot-provided keys.
#include <sys/wait.h>
#include <errno.h>
#include <kenv.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    errno = 0;                                                          \
    if (!(test)) {                                                      \
        fprintf(stderr, "kenv line %d failed (%s), errno %d\n",          \
            __LINE__, #test, errno);                                    \
        exit(1);                                                        \
    }                                                                   \
} while (0)

static char key[KENV_MNAMELEN + 1];
static pid_t owner;
static int created;

static void
cleanup(void)
{
    if (created && getpid() == owner)
        kenv(KENV_UNSET, key, NULL, 0);
}

int
main(void)
{
    char value[KENV_MVALLEN + 2], buf[KENV_MVALLEN + 2];
    owner = getpid();
    int n = snprintf(key, sizeof(key), "swiftbsd_probe_%d_%08x_", owner, arc4random());
    CHECK(n > 0 && n < KENV_MNAMELEN);
    memset(key + n, 'k', KENV_MNAMELEN - n);
    CHECK(atexit(cleanup) == 0);
    CHECK(kenv(KENV_GET, key, buf, sizeof(buf)) == -1 && errno == ENOENT);
    CHECK(setenv(key, "user", 1) == 0);
    CHECK(kenv(KENV_GET, key, buf, sizeof(buf)) == -1 && errno == ENOENT);

    char too_long[KENV_MNAMELEN + 2];
    memset(too_long, 'z', sizeof(too_long) - 1);
    too_long[sizeof(too_long) - 1] = 0;
    CHECK(kenv(KENV_GET, too_long, buf, sizeof(buf)) == -1 && errno == ENAMETOOLONG);
    CHECK(kenv(99, key, NULL, 0) == -1 && errno == EINVAL);
    CHECK(kenv(KENV_SET, key, "kernel", 0) == -1 && errno == EINVAL);
    CHECK(kenv(KENV_SET, key, "kernel", 7) == 0);
    created = 1;
    CHECK(strcmp(getenv(key), "user") == 0);
    memset(buf, '?', sizeof(buf));
    CHECK(kenv(KENV_GET, key, buf, 3) == 3 && memcmp(buf, "ker?", 4) == 0);
    CHECK(kenv(KENV_GET, key, NULL, 0) == 0);
    CHECK(kenv(KENV_GET, key, NULL, 1) == -1 && errno == EFAULT);
    CHECK(kenv(KENV_SET, key, "bad", 3) == -1 && errno == ENAMETOOLONG);
    CHECK(kenv(KENV_GET, key, buf, sizeof(buf)) == 7 && !strcmp(buf, "kernel"));

    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(setuid(65534) == 0);
        CHECK(kenv(KENV_GET, key, buf, sizeof(buf)) == 7 && !strcmp(buf, "kernel"));
        CHECK(kenv(KENV_SET, key, "oops", 5) == -1 && errno == EPERM);
        CHECK(kenv(KENV_UNSET, key, NULL, 0) == -1 && errno == EPERM);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);

    memset(value, 'v', sizeof(value));
    value[KENV_MVALLEN + 1] = 0;
    CHECK(kenv(KENV_SET, key, value, sizeof(value)) == -1 && errno == ENAMETOOLONG);
    value[KENV_MVALLEN] = 0;
    CHECK(kenv(KENV_SET, key, value, sizeof(value)) == 0);
    CHECK(kenv(KENV_GET, key, buf, sizeof(buf)) == KENV_MVALLEN + 1 && !strcmp(buf, value));
    int needed = kenv(KENV_DUMP, NULL, NULL, 0);
    CHECK(needed >= KENV_MNAMELEN + KENV_MVALLEN + 2 && needed <= 1024 * 1024);
    char *dump = malloc(needed + 1);
    CHECK(dump != NULL);
    dump[needed] = '?';
    CHECK(kenv(KENV_DUMP, NULL, dump, 1) == needed);
    CHECK(kenv(KENV_DUMP, NULL, dump, needed) == 0 && dump[needed] == '?');
    int matches = 0;
    for (int offset = 0; offset < needed; ) {
        char *entry = dump + offset;
        char *end = memchr(entry, 0, needed - offset);
        CHECK(end != NULL);
        if (end - entry == KENV_MNAMELEN + KENV_MVALLEN + 1 &&
            !memcmp(entry, key, KENV_MNAMELEN) && entry[KENV_MNAMELEN] == '=' &&
            !strcmp(entry + KENV_MNAMELEN + 1, value))
            ++matches;
        offset += (int)(end - entry) + 1;
    }
    CHECK(matches == 1);
    free(dump);
    CHECK(kenv(KENV_UNSET, key, NULL, 0) == 0);
    created = 0;
    CHECK(kenv(KENV_GET, key, buf, sizeof(buf)) == -1 && errno == ENOENT);
    CHECK(kenv(KENV_UNSET, key, NULL, 0) == -1 && errno == ENOENT);
    puts("kenv probe passed");
    return 0;
}
