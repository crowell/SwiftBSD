#if __STDC_HOSTED__
#include <string.h>
#include "mabi.h"
#else
#include "bsd.h"
#endif
#include "sh_glob.h"

extern int m_dir(const char *path, unsigned index, char *name);

// Consume one pattern atom. An unterminated set is a literal '['.
static int atom(const char **pattern, char c) {
    const char *p = *pattern;
    if (*p == '[') {
        ++p;
        int negate = *p == '!' || *p == '^';
        if (negate) ++p;
        const char *first = p;
        int member = 0;
        while (*p) {
            if (*p == ']' && p != first) {
                *pattern = p + 1;
                return member != negate;
            }
            char lo = *p++, hi = lo;
            if (*p == '-' && p[1] && p[1] != ']') {
                hi = p[1];
                p += 2;
            }
            if (lo <= c && c <= hi) member = 1;
        }
    }
    p = *pattern;
    if (!*p) return 0;
    *pattern = p + 1;
    return *p == '?' || *p == c;
}

// Only the most recent star needs to be retried. Never recurse on input.
static int matches(const char *pattern, const char *s) {
    const char *star = NULL, *retry = NULL;
    if (*s == '.' && *pattern != '.') return 0;
    while (*s) {
        if (*pattern == '*') {
            star = ++pattern;
            retry = s;
        } else if (atom(&pattern, *s)) {
            ++s;
        } else if (star) {
            pattern = star;
            s = ++retry;
        } else return 0;
    }
    while (*pattern == '*') ++pattern;
    return !*pattern;
}

int sh_glob(const char *cwd, const char *pattern, char *out, unsigned size) {
    if (!cwd || !pattern || !out || !size) return -1;
    const char *slash = strrchr(pattern, '/');
    const char *base = slash ? slash + 1 : pattern;
    size_t prefix = (size_t)(base - pattern);
    if (prefix <= M_PATH_MAX + 1 &&
        (strchr(base, '*') || strchr(base, '?') || strchr(base, '['))) {
        // m_dir resolves relative directories against this process's cwd.
        char dir[M_PATH_MAX + 1], leaf[M_PATH_MAX + 1];
        if (slash) {
            size_t n = prefix == 1 ? 1 : prefix - 1;
            memcpy(dir, pattern, n);
            dir[n] = 0;
        }
        unsigned used = 0, count = 0;
        for (unsigned i = 0; ; ++i) {
            int rc = m_dir(slash ? dir : cwd, i, leaf);
            if (rc < 0 && count) return -1;
            if (rc <= 0) break;
            if (!matches(base, leaf)) continue;
            unsigned bytes = (unsigned)(prefix + strlen(leaf) + 1);
            if (bytes > size - used) return -1;
            // Insert directly into the packed result, without a second
            // copy of the directory or a pointer array on the user stack.
            unsigned pos = 0;
            while (pos < used && strcmp(out + pos + prefix, leaf) < 0)
                pos += (unsigned)strlen(out + pos) + 1;
            memmove(out + pos + bytes, out + pos, used - pos);
            memcpy(out + pos, pattern, prefix);
            strcpy(out + pos + prefix, leaf);
            used += bytes;
            ++count;
        }
        if (count) return (int)count;
    }
    if (strlen(pattern) >= size) return -1;
    strcpy(out, pattern);
    return 1;
}
