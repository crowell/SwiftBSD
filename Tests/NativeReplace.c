// Run in a private directory containing this binary as ./probe. Like
// pkg bootstrap, first extract an executable and let it replace itself.
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                         \
    if (!(test)) {                                                               \
        fprintf(stderr, "NativeReplace:%d %s, errno %d\n", __LINE__, #test, errno); \
        return 1;                                                                \
    }                                                                            \
} while (0)

static int
bootstrap(const char *mode)
{
    char bytes[8192];
    ssize_t n;

    CHECK(mkdir("upgrade", 0700) == 0 && chdir("upgrade") == 0);
    CHECK(link("../probe", "alias") == 0);
    CHECK(open("alias", O_WRONLY) == -1 && errno == ETXTBSY);
    int from = open("alias", O_RDONLY);
    int to = open("pkg-static", O_WRONLY | O_CREAT | O_EXCL, 0755);
    CHECK(from >= 0 && to >= 0);
    while ((n = read(from, bytes, sizeof(bytes))) > 0)
        CHECK(write(to, bytes, n) == n);
    CHECK(n == 0 && close(from) == 0 && close(to) == 0);
    execl("./pkg-static", "./pkg-static", mode, "replace", (char *)NULL);
    perror("exec pkg-static");
    return 1;
}

int
main(int argc, char **argv)
{
    CHECK(argc == 2 || argc == 3);
    if (argc == 2)
        return bootstrap(argv[1]);
    CHECK(!strcmp(argv[2], "replace"));
    CHECK(unlink("alias") == 0);
    struct stat before, after;
    CHECK(stat("pkg-static", &before) == 0 && before.st_nlink == 1);
    CHECK(open("pkg-static", O_WRONLY) == -1 && errno == ETXTBSY);
    int dir = open(".", O_RDONLY | O_DIRECTORY);
    int fd = openat(dir, "staged", O_CREAT | O_EXCL | O_WRONLY, 0755);
    CHECK(dir >= 0 && fd >= 0 && write(fd, "new", 3) == 3 && close(fd) == 0);

    if (strcmp(argv[1], "stock") != 0) {
        // SwiftBSD cannot orphan native open descriptors or shared views
        // yet. Failed replacement must preserve both the name and text pin.
        int ro = open("pkg-static", O_RDONLY);
        CHECK(ro >= 0);
        CHECK(renameat(dir, "staged", dir, "pkg-static") == -1 &&
            (errno == EBUSY || errno == ETXTBSY));
        void *view = mmap(NULL, 4096, PROT_READ, MAP_SHARED, ro, 0);
        CHECK(view != MAP_FAILED && close(ro) == 0);
        CHECK(renameat(dir, "staged", dir, "pkg-static") == -1 &&
            (errno == EBUSY || errno == ETXTBSY));
        CHECK(!memcmp(view, "\177ELF", 4) && munmap(view, 4096) == 0);
        CHECK(open("pkg-static", O_WRONLY) == -1 && errno == ETXTBSY);
    }
    CHECK(renameat(dir, "staged", dir, "pkg-static") == 0 && close(dir) == 0);
    CHECK(stat("pkg-static", &after) == 0 && after.st_ino != before.st_ino);
    CHECK(access("staged", F_OK) == -1 && errno == ENOENT);

    // SwiftBSD UFS allocates the first free inode. Its first allocation in
    // this new directory is now free again. Old text must not lock it.
    fd = open("reused", O_CREAT | O_EXCL | O_RDONLY, 0600);
    CHECK(fd >= 0 && fstat(fd, &after) == 0 && close(fd) == 0);
    if (!strcmp(argv[1], "ufs"))
        CHECK(after.st_ino == before.st_ino);
    fd = open("reused", O_WRONLY);
    CHECK(fd >= 0 && write(fd, "free", 4) == 4 && close(fd) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        fd = open("pkg-static", O_WRONLY | O_APPEND);
        CHECK(fd >= 0 && write(fd, "+ok", 3) == 3 && close(fd) == 0);
        _exit(0);
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    puts("Running binary replacement passed");
    return 0;
}
