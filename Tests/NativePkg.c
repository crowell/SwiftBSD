/* Run unchanged under FreeBSD and SwiftBSD, then check the cold disk in FreeBSD. */
#include <sys/stat.h>
#include <sys/wait.h>
#include <dirent.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static long long
now(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t))
        err(1, "clock_gettime");
    return (long long)t.tv_sec * 1000000 + t.tv_nsec / 1000;
}

static void
run(const char *name, char **args)
{
    int status;
    long long start = now();
    pid_t pid = fork();
    if (pid == -1)
        err(1, "fork");
    if (pid == 0) {
        execv(args[0], args);
        err(1, "%s", args[0]);
    }
    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status))
        errx(1, "%s failed", args[1]);
    if (name)
        printf("native-pkg %s us=%lld\n", name, now() - start);
}

static void
grow(const char *name, size_t block, int verify)
{
    static unsigned char data[1048576], buf[65536];
    for (size_t i = 0; i < sizeof(data); ++i)
        data[i] = (i * 17 + (i >> 8) + (i >> 16)) & 255;
    long long start = now();
    if (!verify) {
        int fd = open(name, O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (fd == -1)
            err(1, "create %s", name);
        for (size_t i = 0; i < sizeof(data); i += block)
            if (write(fd, data + i, block) != (ssize_t)block)
                err(1, "write %s at %zu", name, i);
        if (fsync(fd) || close(fd))
            err(1, "sync %s", name);
        printf("native-pkg %s us=%lld\n", name, now() - start);
    }
    int fd = open(name, O_RDONLY);
    if (fd == -1)
        err(1, "open %s", name);
    for (size_t i = 0; i < sizeof(data); i += sizeof(buf))
        if (read(fd, buf, sizeof(buf)) != sizeof(buf) || memcmp(buf, data + i, sizeof(buf)))
            errx(1, "data mismatch %s at %zu", name, i);
    if (read(fd, buf, 1) || close(fd))
        errx(1, "EOF %s", name);
}

static void
append_checks(int verify)
{
    const char *name = "append-check";
    static const char expected[] = "abcdeXYZijklm";
    char buf[sizeof(expected)];
    struct stat st;
    if (!verify) {
        int fd = open(name, O_RDWR | O_APPEND | O_CREAT | O_EXCL, 0600);
        int other = open(name, O_RDWR);
        if (fd < 0 || other < 0)
            err(1, "open append");
        if (write(fd, "abc", 3) != 3 || write(fd, "de", 2) != 2 ||
            write(fd, "fgh", 3) != 3 || pread(other, buf, 8, 0) != 8 ||
            memcmp(buf, "abcdefgh", 8))
            errx(1, "append visibility");
        if (write(fd, "ijk", 3) != 3 || pwrite(other, "XYZ", 3, 5) != 3 ||
            write(fd, "lm", 2) != 2 || fstat(other, &st) || st.st_size != 13 ||
            lseek(other, 0, SEEK_END) != 13 || fdatasync(fd) || close(other) || close(fd))
            errx(1, "append offset");
    }
    int fd = open(name, O_RDONLY);
    if (fd == -1 || read(fd, buf, sizeof(buf)) != sizeof(expected) - 1 ||
        memcmp(buf, expected, sizeof(expected) - 1) || close(fd))
        errx(1, "append contents");
}

static void
listing(const char *name, const char *expected)
{
    DIR *dir = opendir(name);
    struct dirent *ent;
    int found = 0;
    if (!dir)
        err(1, "opendir %s", name);
    errno = 0;
    while ((ent = readdir(dir)) != NULL) {
        if (!strcmp(ent->d_name, ".") || !strcmp(ent->d_name, ".."))
            continue;
        if (!expected || strcmp(ent->d_name, expected) || ++found != 1)
            errx(1, "unexpected entry in %s: %s", name, ent->d_name);
    }
    if (errno)
        err(1, "readdir %s", name);
    if (closedir(dir) || found != (expected != NULL))
        errx(1, "incomplete listing: %s", name);
}

static void
listing_checks(int verify)
{
    if (!verify) {
        if (mkdir("listing-a", 0700) || mkdir("listing-b", 0700))
            err(1, "mkdir");
        listing("listing-a", NULL);
        listing("listing-b", NULL);
        int fd = open("listing-a/file", O_CREAT | O_EXCL | O_WRONLY, 0600);
        if (fd < 0 || close(fd))
            err(1, "create listing entry");
        listing("listing-a", "file");
        listing("listing-b", NULL);
        if (rename("listing-a/file", "listing-b/moved"))
            err(1, "rename listing entry");
        listing("listing-a", NULL);
        listing("listing-b", "moved");
        if (rmdir("listing-a") || mkdir("listing-c", 0700))
            err(1, "replace directory");
        listing("listing-c", NULL);
        if (link("listing-b/moved", "listing-c/alias") || unlink("listing-b/moved"))
            err(1, "move link");
    }
    listing("listing-c", "alias");
    listing("listing-b", NULL);
}

int
main(int argc, char **argv)
{
    int verify = argc == 2 && !strcmp(argv[1], "verify");
    setvbuf(stdout, NULL, _IONBF, 0);
    grow("grow4k", 4096, verify);
    grow("grow64k", 65536, verify);
    if (!verify) {
        run("pkg", (char *[]){"./pkg-static", "add", "-f", "./pkg.pkg", NULL});
        run("apps", (char *[]){"./pkg-static", "add", "./figlet.pkg", "./oniguruma.pkg",
            "./jq.pkg", "./tree.pkg", NULL});
    }
    /* Same size and sync policy as the first file, once the disk has
       serviced writes. Keep it outside both original package timers. */
    grow("repeat4k", 4096, verify);
    append_checks(verify);
    listing_checks(verify);
    run(NULL, (char *[]){"/usr/local/sbin/pkg-static", "check", "-s",
        "pkg", "figlet", "oniguruma", "jq", "tree", NULL});
    run(NULL, (char *[]){"/usr/local/bin/jq", "-ne", "2+2 == 4", NULL});
    puts("Native packages passed");
    return 0;
}
