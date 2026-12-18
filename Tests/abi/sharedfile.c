#include <sys/types.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "sharedfile:%d %s, errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)
int main(void)
{
    int fd = open("/bin/sh", O_RDONLY);
    size_t n = getpagesize();
    CHECK(fd >= 0);
    unsigned char *p = mmap(NULL, n + 1, PROT_READ, MAP_SHARED, fd, 0);
    CHECK(p != MAP_FAILED && !memcmp(p, "\177ELF", 4));
    CHECK(mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) == MAP_FAILED && errno == EACCES);
    CHECK(close(fd) == 0 && mprotect(p, n, PROT_NONE) == 0);
    CHECK(mprotect(p, n, PROT_READ) == 0 && p[1] == 'E');
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(p[3] == 'F' && mprotect(p, n, PROT_READ | PROT_WRITE) == -1 && errno == EACCES);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(mprotect(p+n, n, PROT_READ | PROT_WRITE) == -1 && errno == EACCES);
    CHECK(munmap(p, n + 1) == 0);
    const char *path = "/tmp/private-write-map";
    fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
    CHECK(fd >= 0 && write(fd, "abc", 3) == 3);
    int reader = open(path, O_RDONLY);
    CHECK(reader >= 0 && unlink(path) == 0);
    CHECK(mmap(NULL, 3, PROT_READ, MAP_PRIVATE, fd, 0) == MAP_FAILED && errno == EACCES);
    CHECK(mmap(NULL, 3, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0) == MAP_FAILED && errno == EACCES);
    p = mmap(NULL, 3, PROT_WRITE, MAP_PRIVATE, fd, 0);
    CHECK(p != MAP_FAILED);
    p[0] = 'z';
    char original[3];
    CHECK(read(reader, original, 3) == 3 && !memcmp(original, "abc", 3));
    CHECK(munmap(p, 3) == 0 && close(reader) == 0 && close(fd) == 0);
    puts("sharedfile probe passed");
    return 0;
}
