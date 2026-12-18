#include <sys/types.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "fexecve line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(int argc, char **argv)
{
    CHECK(argc == 1 && access(argv[0], R_OK | X_OK) == 0);
    CHECK(access(argv[0], W_OK) == -1 && errno == ETXTBSY);
    CHECK(faccessat(AT_FDCWD, argv[0], W_OK, 0) == -1 && errno == ETXTBSY);
    CHECK(open(argv[0], O_WRONLY) == -1 && errno == ETXTBSY);
    char *args[] = {"sh", "-c", "test \"$PROBE\" = ok && test \"$1\" = passed",
        "sh", "passed", NULL};
    char *env[] = {"PROBE=ok", NULL};
    CHECK(fexecve(-1, args, env) == -1 && errno == EBADF);
    int fd = open("/etc/passwd", O_RDONLY);
    CHECK(fd >= 0 && fexecve(fd, args, env) == -1 && errno == EACCES);
    CHECK(close(fd) == 0);
    CHECK(eaccess(argv[0], W_OK) == -1 && errno == ETXTBSY);

    fd = open("/bin/sh", O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 0 && lseek(fd, 64, SEEK_SET) == 64);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        fexecve(fd, args, env);
        perror("fexecve /bin/sh");
        _exit(99);
    }
    CHECK(close(fd) == 0);
    int status;
    CHECK(waitpid(child, &status, 0) == child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("fexecve probe passed");
    return 0;
}
