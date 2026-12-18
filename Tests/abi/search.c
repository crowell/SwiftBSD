// O_SEARCH and O_EXEC share one FreeBSD open mode. Exercise both without
// root's implicit directory-search permission in a disposable guest.
#include <sys/types.h>
#include <sys/stat.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do {                                                \
    if (!(expr)) {                                                      \
        fprintf(stderr, "search line %d failed (%s), errno %d\n",        \
            __LINE__, #expr, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    const char *dir = "/tmp/search-probe-dir";
    struct stat st;
    char buf[1024];
    // The GENERIC mini-memstick mounts its test /tmp mode 0755.
    CHECK(mkdir(dir, 0700) == 0 && chown(dir, 65534, 65534) == 0);
    CHECK(setresuid(65534, 65534, 0) == 0);
    int plain = open(dir, O_RDONLY);
    CHECK(plain >= 0 && mkdirat(plain, "nested", 0) == 0);
    CHECK(open(dir, O_SEARCH | O_WRONLY) == -1 && errno == EINVAL);
    CHECK(open(dir, O_SEARCH | O_RDWR) == -1 && errno == EINVAL);
    CHECK(open(dir, O_SEARCH | O_TRUNC) == -1 && errno == EISDIR);

    int create = openat(plain, "prog", O_CREAT | O_EXCL | O_SEARCH, 0600);
    CHECK(create >= 0 && fcntl(create, F_GETFL) == O_EXEC);
    CHECK(openat(create, "other", O_RDONLY) == -1 && errno == ENOTDIR);
    CHECK(openat(plain, "prog", O_EXEC) == -1 && errno == EACCES);
    CHECK(openat(plain, "prog", O_SEARCH | O_DIRECTORY) == -1 && errno == ENOTDIR);
    int data = openat(plain, "prog", O_RDWR);
    CHECK(data >= 0 && write(data, "x", 1) == 1 && fchmod(data, 0100) == 0);
    CHECK(openat(plain, "prog", O_EXEC | O_TRUNC) == -1 && errno == EACCES);
    int execfd = openat(plain, "prog", O_EXEC);
    CHECK(execfd >= 0 && fstat(execfd, &st) == 0 && st.st_size == 1);
    CHECK(read(execfd, buf, 1) == -1 && errno == EBADF);
    CHECK(pread(execfd, buf, 1, 0) == -1 && errno == EBADF);
    CHECK(copy_file_range(execfd, NULL, data, NULL, 1, 0) == -1 && errno == EBADF);
    CHECK(fchmod(data, 0600) == 0 && close(data) == 0 && close(execfd) == 0 && close(create) == 0);

    CHECK(fchmod(plain, 0100) == 0);
    CHECK(open(dir, O_RDONLY) == -1 && errno == EACCES);
    int search = open(dir, O_SEARCH);
    CHECK(search >= 0 && fcntl(search, F_GETFL) == O_SEARCH);
    CHECK(getdents(search, buf, sizeof(buf)) == -1 && errno == EBADF);
    CHECK(fchmod(search, 0) == 0);
    CHECK(open(dir, O_SEARCH) == -1 && errno == EACCES);
    CHECK(openat(plain, "prog", O_RDONLY) == -1 && errno == EACCES);
    CHECK(faccessat(plain, "prog", W_OK, 0) == -1 && errno == EACCES);
    CHECK(faccessat(search, "prog", W_OK, 0) == 0);
    CHECK(fstatat(search, "prog", &st, 0) == 0 && st.st_size == 1);
    // Only the initial directory's search check may be skipped.
    CHECK(fstatat(search, "nested/missing", &st, 0) == -1 && errno == EACCES);
    int fd = openat(search, "prog", O_RDONLY);
    CHECK(fd >= 0 && read(fd, buf, 1) == 1 && buf[0] == 'x' && close(fd) == 0);
    CHECK(fchmod(search, 0700) == 0 && close(search) == 0);
    CHECK(unlinkat(plain, "prog", 0) == 0 && unlinkat(plain, "nested", AT_REMOVEDIR) == 0);
    CHECK(close(plain) == 0 && seteuid(0) == 0 && rmdir(dir) == 0);
    puts("search probe passed");
    return 0;
}
