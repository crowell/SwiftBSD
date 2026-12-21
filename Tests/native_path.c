#include "native_path.h"
#include "mabi.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void check(const char *cwd, const char *path, const char *expected) {
    char buf[M_PATH_MAX + 1];
    memset(buf, '!', sizeof buf);
    assert(native_path(cwd, path, buf) == 0);
    assert(!strcmp(expected, buf));
}

int main(void) {
    check("/", "/", "/");
    check("/tmp", ".", "/tmp");
    check("/", "../../../", "/");
    check("/dev/led", "..", "/dev");
    check("/dev/led", "../..//../", "/");
    check("/dev/led", "./../led//red/", "/dev/led/red");
    check("/dev/led", "../../tmp/../rescue/./sh", "/rescue/sh");
    check("/dev/led", "///tmp/.foo-Bar_59", "/tmp/.foo-Bar_59");
    check("/tmp", "...", "/tmp/...");
    check("/rescue", "[", "/rescue/[");
    check("/", "tmp/../rescue/[", "/rescue/[");
    check("/rescue", "../rescue//[", "/rescue/[");
    check("/tmp", "/proc/0/status", "/proc/0/status");

    char dest[M_PATH_MAX + 1];
    assert(native_path(NULL, ".", dest) == -M_EFAULT);
    assert(native_path("/", NULL, dest) == -M_EFAULT);
    assert(native_path("/", ".", NULL) == -M_EFAULT);
    assert(native_path("tmp", "file", dest) == -M_EINVAL);
    assert(native_path("/", "", dest) == -M_ENOENT);
    const char *invalid[] = {
        "/bad name", "/tmp/a?b", "/tmp/a*b", "/tmp/a\\b", "/tmp/\177",
        "/tmp/\200", "/tmp/\n", "/tmp/a\tb", "/tmp/\001", "/dev/x:1",
        "/tmp/[", "/[", "/abcdef/[", "/rescue/x[", "/rescue/[]", "/rescue/]",
        "/tmp/a?/../file", NULL
    };
    for (unsigned i = 0; invalid[i]; ++i)
        assert(native_path("/", invalid[i], dest) == -M_EINVAL);

    char path[M_PATH_MAX + 2];
    memset(path, 'x', sizeof path);
    memcpy(path, "/tmp/", 5);
    path[M_PATH_MAX] = 0;
    check("/", path, path);
    check("/tmp", path + 5, path);
    check(path, ".", path);
    assert(native_path(path, "x", dest) == -M_ENAMETOOLONG);
    path[M_PATH_MAX] = 'x';
    path[M_PATH_MAX+1] = 0;
    assert(native_path("/", path, dest) == -M_ENAMETOOLONG);
    assert(native_path("/tmp", path + 5, dest) == -M_ENAMETOOLONG);
    assert(native_path(path, ".", dest) == -M_ENAMETOOLONG);
    memset(path, '/', M_PATH_MAX + 1);
    assert(native_path("/", path, dest) == -M_ENAMETOOLONG);
    puts("SwiftBSD-M native cwd, path normalization and limits passed");
}
