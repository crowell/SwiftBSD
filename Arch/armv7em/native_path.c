#include "native_path.h"
#include "mabi.h"

static int valid_char(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
           (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
}

int native_path(const char *cwd, const char *path, char *dest) {
    if (!cwd || !path || !dest) return -M_EFAULT;
    if (*cwd != '/') return -M_EINVAL;
    if (!*path) return -M_ENOENT;
    unsigned n = 0;
    if (*path != '/') {
        while (cwd[n]) {
            if (n == M_PATH_MAX) return -M_ENAMETOOLONG;
            dest[n] = cwd[n];
            ++n;
        }
    } else dest[n++] = '/';

    unsigned i = 0;
    while (path[i]) {
        if (i == M_PATH_MAX) return -M_ENAMETOOLONG;
        if (path[i] == '/') { ++i; continue; }
        unsigned start = i;
        while (path[i] && path[i] != '/') {
            if (i == M_PATH_MAX) return -M_ENAMETOOLONG;
            ++i;
        }
        unsigned len = i - start;
        const char *part = path + start;
        if (part[0] == '.') {
            if (len == 1) continue;
            if (len == 2 && part[1] == '.') {
                while (n > 1 && dest[--n] != '/') {}
                continue;
            }
        }
        if (n + (n != 1) + len > M_PATH_MAX) return -M_ENAMETOOLONG;
        // The test applet is the only program with a non-filename character.
        if (len == 1 && part[0] == '[' && n == 7) {
            for (unsigned j = 0; j < n; ++j)
                if (dest[j] != "/rescue"[j]) return -M_EINVAL;
        } else {
            for (unsigned j = 0; j < len; ++j)
                if (!valid_char(part[j])) return -M_EINVAL;
        }
        if (n != 1) dest[n++] = '/';
        for (unsigned j = 0; j < len; ++j) dest[n++] = part[j];
    }
    dest[n] = 0;
    return 0;
}
