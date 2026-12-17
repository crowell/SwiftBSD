// FreeBSD 15.2 libc inotify. Only the guest's volatile /tmp tree is used.
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "notify line %d failed (%s), errno %d\n",       \
            __LINE__, #test, errno);                                    \
        exit(1);                                                        \
    }                                                                   \
} while (0)

static unsigned
event(int fd, int wd, unsigned mask, const char *name)
{
    _Alignas(struct inotify_event) unsigned char buffer[272];
    struct inotify_event *ev = (struct inotify_event *)buffer;
    size_t length = name == NULL ? 0 : (strlen(name) + 4) & ~(size_t)3;
    ssize_t size = sizeof(*ev) + length;
    CHECK(read(fd, buffer, size) == size);
    CHECK(ev->wd == wd && ev->mask == mask && ev->len == length);
    CHECK(name == NULL || strcmp(name, ev->name) == 0);
    return ev->cookie;
}

int
main(void)
{
    const char *directory = "/tmp/watch";
    CHECK(mkdir(directory, 0700) == 0);
    int dir = open(directory, O_RDONLY | O_DIRECTORY);
    int fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    CHECK(dir >= 0 && fd >= 0 && (fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0);
    int parent = inotify_add_watch(fd, directory, IN_CREATE | IN_ONLYDIR);
    CHECK(parent >= 0);
    CHECK(inotify_add_watch(fd, directory, IN_MASK_CREATE | IN_MODIFY) == -1 && errno == EEXIST);
    CHECK(inotify_add_watch(fd, directory, IN_MASK_ADD | IN_MOVE | IN_DELETE |
        IN_MODIFY | IN_CLOSE_WRITE) == parent);
    struct pollfd pfd = { .fd = fd, .events = POLLIN };
    CHECK(poll(&pfd, 1, 0) == 0);
    char buf[256];
    CHECK(read(fd, buf, sizeof(buf)) == -1 && errno == EAGAIN);

    // Wake a waiter in a different process, including for creation alone.
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(close(fd) == 0);
        usleep(50000);
        int file = openat(dir, "item", O_CREAT | O_EXCL | O_RDONLY, 0600);
        _exit(file < 0 ? 2 : 0);
    }
    CHECK(poll(&pfd, 1, 2000) == 1 && (pfd.revents & POLLIN) != 0);
    int status, size;
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(ioctl(fd, FIONREAD, &size) == 0 && size == 24);
    CHECK(read(fd, buf, 16) == -1 && errno == EINVAL);
    CHECK(event(fd, parent, IN_CREATE, "item") == 0);

    int watch = inotify_add_watch_at(fd, dir, "item", IN_MODIFY | IN_MOVE_SELF | IN_DELETE_SELF);
    CHECK(watch >= 0 && watch != parent);
    int file = openat(dir, "item", O_WRONLY);
    CHECK(file >= 0 && write(file, "text", 4) == 4 && close(file) == 0);
    event(fd, watch, IN_MODIFY, NULL);
    event(fd, parent, IN_MODIFY, "item");
    event(fd, parent, IN_CLOSE_WRITE, "item");
    CHECK(renameat(dir, "item", dir, "moved") == 0);
    event(fd, watch, IN_MOVE_SELF, NULL);
    unsigned cookie = event(fd, parent, IN_MOVED_FROM, "item");
    // FreeBSD uses the pre-increment value, which can be zero.
    CHECK(event(fd, parent, IN_MOVED_TO, "moved") == cookie);
    CHECK(renameat(dir, "moved", dir, "final") == 0);
    event(fd, watch, IN_MOVE_SELF, NULL);
    unsigned next = event(fd, parent, IN_MOVED_FROM, "moved");
    CHECK(next != cookie && event(fd, parent, IN_MOVED_TO, "final") == next);
    CHECK(unlinkat(dir, "final", 0) == 0);
    event(fd, watch, IN_DELETE_SELF, NULL);
    event(fd, watch, IN_IGNORED, NULL);
    event(fd, parent, IN_DELETE, "final");
    CHECK(inotify_rm_watch(fd, watch) == -1 && errno == EINVAL);
    CHECK(inotify_rm_watch(fd, parent) == 0);
    event(fd, parent, IN_IGNORED, NULL);
    CHECK(poll(&pfd, 1, 0) == 0);
    CHECK(close(dir) == 0 && rmdir(directory) == 0 && close(fd) == 0);
    puts("notify probe passed");
    return 0;
}
