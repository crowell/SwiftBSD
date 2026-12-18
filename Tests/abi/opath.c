// FreeBSD path descriptors pin a vnode without opening it for data I/O.
#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(expr) do {                                                \
    if (!(expr)) {                                                      \
        fprintf(stderr, "opath line %d (%s), errno %d\n",                \
            __LINE__, #expr, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    char path[] = "/tmp/opath.XXXXXX", data[8];
    struct stat sb;
    struct kevent change, event;
    struct timespec now = {0};
    int status, flags, value = 0;
    CHECK(mkdtemp(path) != NULL && chdir(path) == 0);
    int fresh = open("fresh", O_PATH | O_CREAT | O_TRUNC, 0600);
    CHECK(fresh >= 0 && fstat(fresh, &sb) == 0 && sb.st_size == 0);
    CHECK(close(fresh) == 0 && unlink("fresh") == 0);
    int file = open("file", O_RDWR | O_CREAT | O_EXCL, 0600);
    CHECK(file >= 0 && write(file, "abc", 3) == 3 && close(file) == 0);
    int fd = open("file", O_PATH | O_RDWR);
    CHECK(fd >= 0 && (flags = fcntl(fd, F_GETFL)) >= 0 && (flags & O_PATH));
    CHECK((flags & O_ACCMODE) == 0);
    CHECK(read(fd, data, 1) == -1 && errno == EBADF);
    CHECK(write(fd, data, 1) == -1 && errno == EBADF);
    CHECK(open("file", O_PATH | O_TRUNC) == -1 && errno == EINVAL);
    CHECK(fstat(fd, &sb) == 0 && sb.st_size == 3);
    CHECK(ioctl(fd, FIONBIO, &value) == -1 && errno == EBADF);
    CHECK(ioctl(fd, FIONREAD, &value) == -1 && errno == EBADF);
    int device = open("/dev/null", O_PATH);
    CHECK(device >= 0 && ioctl(device, FIONBIO, &value) == -1 && errno == EBADF);
    CHECK(close(device) == 0);
    // Empty-path lookups still require the matching Capsicum rights.
    int limited = dup(fd);
    cap_rights_t rights;
    CHECK(limited >= 0 && cap_rights_limit(limited,
        cap_rights_init(&rights, CAP_READ, CAP_LOOKUP)) == 0);
    CHECK(openat(limited, "", O_EMPTY_PATH | O_WRONLY) == -1 && errno == ENOTCAPABLE);
    int reopened = openat(limited, "", O_EMPTY_PATH | O_RDONLY);
    CHECK(reopened >= 0 && read(reopened, data, sizeof(data)) == 3);
    CHECK(fstat(reopened, &sb) == -1 && errno == ENOTCAPABLE);
    CHECK(close(reopened) == 0 && close(limited) == 0);
    CHECK(symlink("file", "alias") == 0);
    int sl = open("alias", O_SYMLINK);
    CHECK(sl >= 0 && fstat(sl, &sb) == 0 && S_ISLNK(sb.st_mode));
    CHECK(readlinkat(sl, "", data, sizeof(data)) == 4 && memcmp(data, "file", 4) == 0);
    CHECK(openat(sl, "", O_EMPTY_PATH) == -1 && errno == EMLINK);
    CHECK(close(sl) == 0 && unlink("alias") == 0);

    // A metadata-only open of a mode-000 file does not imply read access
    // when reopening the same inode through an empty path.
    CHECK(chmod(".", 0755) == 0 && chmod("file", 0) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (setuid(65534) != 0)
            _exit(1);
        int metadata = open("file", O_PATH);
        _exit(metadata < 0 || fstat(metadata, &sb) != 0 ||
            openat(metadata, "", O_EMPTY_PATH | O_RDONLY) != -1 || errno != EACCES);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(chmod("file", 0600) == 0 && link("file", "hard") == 0);
    int q = kqueue();
    CHECK(q >= 0);
    EV_SET(&change, fd, EVFILT_VNODE, EV_ADD | EV_CLEAR, NOTE_DELETE, 0, NULL);
    CHECK(kevent(q, &change, 1, NULL, 0, NULL) == 0);
    for (int i = 0; i < 2; ++i) {
        CHECK(unlink(i ? "hard" : "file") == 0);
        CHECK(kevent(q, NULL, 0, &event, 1, &now) == 1);
        CHECK(event.ident == (uintptr_t)fd && event.filter == EVFILT_VNODE &&
            event.fflags == NOTE_DELETE && event.data == 0);
        CHECK(kevent(q, NULL, 0, &event, 1, &now) == 0);
    }
    file = openat(fd, "", O_EMPTY_PATH | O_RDONLY);
    CHECK(file >= 0 && read(file, data, sizeof(data)) == 3 && memcmp(data, "abc", 3) == 0);
    CHECK(close(file) == 0 && close(fd) == 0);
    CHECK(kevent(q, NULL, 0, &event, 1, &now) == 0 && close(q) == 0);
    CHECK(chdir("/") == 0 && rmdir(path) == 0);
    puts("opath probe passed");
    return 0;
}
