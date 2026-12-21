// Freestanding libc for the native utility image. There is one copy of
// these data and BSS sections for each live utility.
#include "bsd.h"
#include "../user.h"

struct bsd_file {
    int fd;
    unsigned char *buffer;
    unsigned pos, end;
    bool used, output, error, eof, unbuffered;
    unsigned char storage[BUFSIZ];
};

static FILE streams[M_FD_MAX];
FILE *stdin, *stdout, *stderr;

int errno;
static const char *program;

void bsd_init(const char *argv0) {
    stdin = streams; stdout = streams + 1; stderr = streams + 2;
    optind = opterr = 1;
    for (int i = 0; i <= STDERR_FILENO; ++i) {
        streams[i].fd = i;
        streams[i].used = true;
        streams[i].output = i != STDIN_FILENO;
    }
    const char *slash = strrchr(argv0, '/');
    program = slash ? slash + 1 : argv0;
}
const char *getprogname(void) { return program; }

static int result(int rc) {
    if (rc >= 0) return rc;
    errno = -rc;
    return -1;
}

pid_t getpid(void) { return result(m_call(M_SYS_GETPID, 0, 0, 0)); }

int open(const char *path, int flags, ...) {
    unsigned mode;
    switch (flags) {
    case O_RDONLY: mode = M_O_RDONLY; break;
    case O_WRONLY | O_CREAT | O_TRUNC: mode = M_O_TRUNC; break;
    case O_WRONLY | O_CREAT | O_APPEND: mode = M_O_APPEND; break;
    default: return result(-EINVAL);
    }
    return result(m_open((const unsigned char *)path, mode, strlen(path)));
}
int unlink(const char *path) {
    return result(m_call(M_SYS_UNLINK, (unsigned)(uintptr_t)path, strlen(path), 0));
}
int close(int fd) { return result(m_call(M_SYS_CLOSE, fd, 0, 0)); }

// A short read is valid. Never wait for a second console line to fill a buffer.
ssize_t read(int fd, void *buf, size_t count) {
    return result(m_read(fd, buf, count > M_IO_MAX ? M_IO_MAX : count));
}

static ssize_t send_bytes(int fd, const unsigned char *p, size_t count) {
    size_t done = 0;
    while (done < count) {
        size_t n = count - done;
        int rc = m_write(fd, p + done, n > M_IO_MAX ? M_IO_MAX : n);
        if (rc <= 0) {
            errno = rc ? -rc : EIO;
            return done ? (ssize_t)done : -1;
        }
        done += rc;
    }
    return (ssize_t)done;
}

ssize_t write(int fd, const void *buf, size_t count) {
    if (count > INT_MAX) return result(-EINVAL);
    if ((fd == STDOUT_FILENO && fflush(stdout)) ||
        (fd == STDERR_FILENO && fflush(stderr))) return -1;
    return send_bytes(fd, buf, count);
}

ssize_t writev(int fd, const struct iovec *iov, int count) {
    if (count < 0 || count > IOV_MAX) return result(-EINVAL);
    size_t total = 0;
    for (int i = 0; i < count; ++i) {
        if (iov[i].iov_len > INT_MAX - total) return result(-EINVAL);
        total += iov[i].iov_len;
    }
    ssize_t done = 0;
    for (int i = 0; i < count; ++i) {
        ssize_t n = write(fd, iov[i].iov_base, iov[i].iov_len);
        if (n < 0) return done ? done : -1;
        done += n;
        if ((size_t)n != iov[i].iov_len) break;
    }
    return done;
}

static int open_flags(const char *mode) {
    if (!*mode || (mode[1] && strcmp(mode + 1, "b"))) return result(-EINVAL);
    switch (mode[0]) {
    case 'r': return O_RDONLY;
    case 'w': return O_WRONLY | O_CREAT | O_TRUNC;
    case 'a': return O_WRONLY | O_CREAT | O_APPEND;
    default: return result(-EINVAL);
    }
}

FILE *fdopen(int fd, const char *mode) {
    int flags = open_flags(mode);
    if (flags < 0) return NULL;
    if ((unsigned)fd >= M_FD_MAX) { errno = EBADF; return NULL; }
    FILE *f = &streams[fd];
    if (f->used) {
        if (fd < 3 && f->output == (flags != O_RDONLY)) return f;
        errno = M_EBUSY;
        return NULL;
    }
    f->fd = fd;
    f->used = true;
    f->output = flags != O_RDONLY;
    return f;
}

FILE *fopen(const char *path, const char *mode) {
    int flags = open_flags(mode);
    if (flags < 0) return NULL;
    int fd = open(path, flags);
    if (fd < 0) return NULL;
    FILE *f = fdopen(fd, mode);
    if (!f) close(fd);
    return f;
}

int fileno(FILE *f) { return f->fd; }
int feof(FILE *f) { return f->eof; }
int ferror(FILE *f) { return f->error; }
void clearerr(FILE *f) { f->eof = f->error = false; }

static unsigned char *bytes(FILE *f) { return f->buffer ? f->buffer : f->storage; }

int fflush(FILE *f) {
    if (!f) {
        int rc = 0;
        for (unsigned i = 0; i < M_FD_MAX; ++i)
            if (streams[i].used && streams[i].output && fflush(&streams[i])) rc = EOF;
        return rc;
    }
    if (!f->used) return result(-EBADF);
    if (!f->output) return 0;
    if (f->end && send_bytes(f->fd, bytes(f), f->end) != (ssize_t)f->end)
        f->error = true;
    f->end = 0;
    return f->error ? EOF : 0;
}

void setbuf(FILE *f, char *buf) {
    f->buffer = (unsigned char *)buf;
    f->unbuffered = !buf;
}

int fclose(FILE *f) {
    int rc = fflush(f);
    if (close(f->fd) < 0) rc = EOF;
    memset(f, 0, sizeof *f);
    return rc;
}

int fgetc(FILE *f) {
    if (!f->used || f->output) { f->error = true; return result(-EBADF); }
    if (f->error || f->eof) return EOF;
    if (f->pos == f->end) {
        int n = read(f->fd, bytes(f), f->unbuffered ? 1 : BUFSIZ);
        if (n <= 0) {
            f->error = n < 0;
            f->eof = n == 0;
            return EOF;
        }
        f->pos = 0;
        f->end = (unsigned)n;
    }
    return bytes(f)[f->pos++];
}

int fputc(int c, FILE *f) {
    if (!f->used || !f->output) { f->error = true; return result(-EBADF); }
    if (f->error) return EOF;
    bytes(f)[f->end++] = (unsigned char)c;
    if ((f->end == BUFSIZ || f->unbuffered ||
         ((f == stdout || f == stderr) && c == '\n')) && fflush(f)) return EOF;
    return (unsigned char)c;
}

int getchar(void) { return fgetc(stdin); }
int putchar(int c) { return fputc(c, stdout); }
int fputs(const char *s, FILE *f) {
    while (*s) if (fputc(*s++, f) == EOF) return EOF;
    return 0;
}
int puts(const char *s) { return fputs(s, stdout) ? EOF : putchar('\n'); }

char *fgets(char *s, int size, FILE *f) {
    if (size <= 0) { errno = EINVAL; return NULL; }
    int n = 0;
    while (n < size - 1) {
        int c = fgetc(f);
        if (c == EOF) {
            if (!n || f->error) return NULL;
            break;
        }
        s[n++] = (char)c;
        if (c == '\n') break;
    }
    s[n] = 0;
    return s;
}

int readline(FILE *f, char *s, size_t size) {
    if (!size || size > INT_MAX) return result(-EINVAL);
    size_t n = 0;
    for (;;) {
        int c = fgetc(f);
        if (c == EOF) break;
        if (n == size - 1) {
            while (c != '\n' && c != EOF) c = fgetc(f);
            s[n] = 0;
            return result(-EOVERFLOW);
        }
        s[n++] = (char)c;
        if (c == '\n') break;
    }
    s[n] = 0;
    return f->error ? -1 : (int)n;
}

_Noreturn void exit(int status) {
    if (fflush(NULL) && !status) status = 1;
    m_exit(status);
}

void *memcpy(void *dst, const void *src, size_t n) {
    unsigned char *d = dst;
    const unsigned char *s = src;
    for (size_t i = 0; i < n; ++i) d[i] = s[i];
    return dst;
}
void *memmove(void *dst, const void *src, size_t n) {
    if ((uintptr_t)dst <= (uintptr_t)src) return memcpy(dst, src, n);
    while (n) {
        --n;
        ((unsigned char *)dst)[n] = ((const unsigned char *)src)[n];
    }
    return dst;
}
void *memset(void *dst, int c, size_t n) {
    for (size_t i = 0; i < n; ++i) ((unsigned char *)dst)[i] = (unsigned char)c;
    return dst;
}
void *memchr(const void *src, int c, size_t n) {
    const unsigned char *p = src;
    for (size_t i = 0; i < n; ++i)
        if (p[i] == (unsigned char)c) return (void *)(p + i);
    return NULL;
}
int memcmp(const void *lhs, const void *rhs, size_t n) {
    const unsigned char *a = lhs, *b = rhs;
    for (size_t i = 0; i < n; ++i)
        if (a[i] != b[i]) return a[i] - b[i];
    return 0;
}
size_t strlen(const char *s) {
    const char *start = s;
    while (*s) ++s;
    return (size_t)(s - start);
}
int strncmp(const char *s, const char *t, size_t n) {
    while (n--) {
        if (*s != *t) return (unsigned char)*s - (unsigned char)*t;
        if (!*s) break;
        ++s; ++t;
    }
    return 0;
}
int strcmp(const char *s, const char *t) { return strncmp(s, t, SIZE_MAX); }
char *strchr(const char *s, int c) {
    do { if (*s == (char)c) return (char *)s; } while (*s++);
    return NULL;
}
char *strrchr(const char *s, int c) {
    const char *last = NULL;
    do { if (*s == (char)c) last = s; } while (*s++);
    return (char *)last;
}
char *strsep(char **sp, const char *delim) {
    char *start = *sp, *p = start;
    if (!p) return NULL;
    while (*p && !strchr(delim, *p)) ++p;
    if (*p) { *p = 0; *sp = p + 1; }
    else *sp = NULL;
    return start;
}
char *strstr(const char *s, const char *needle) {
    size_t n = strlen(needle);
    if (!n) return (char *)s;
    while (*s) {
        if (!strncmp(s, needle, n)) return (char *)s;
        ++s;
    }
    return NULL;
}
char *strcpy(char *dst, const char *src) {
    return memcpy(dst, src, strlen(src) + 1);
}
size_t strlcpy(char *dst, const char *src, size_t cap) {
    size_t len = strlen(src);
    if (cap) {
        size_t count = len < cap ? len : cap - 1;
        memcpy(dst, src, count);
        dst[count] = 0;
    }
    return len;
}

static unsigned digit(int c) {
    return isdigit(c) ? c - '0' : isalpha(c) ? tolower(c) - 'a' + 10 : 36;
}
static unsigned long parse(const char *s, char **end, unsigned base, bool sign) {
    if (end) *end = (char *)s;
    if (base == 1 || base > 36) { errno = EINVAL; return 0; }
    while (isspace(*s)) ++s;
    bool negative = *s == '-';
    if (negative || *s == '+') ++s;
    if ((!base || base == 16) && *s == '0' && tolower(s[1]) == 'x' && digit(s[2]) < 16) {
        base = 16;
        s += 2;
    }
    if (!base) base = *s == '0' ? 8 : 10;
    if (digit(*s) >= base) return 0;
    unsigned long limit = sign ? (unsigned long)LONG_MAX + negative : ULONG_MAX;
    unsigned long cutoff = limit / base, value = 0;
    unsigned cutlim = limit % base;
    bool overflow = false;
    for (unsigned d; (d = digit(*s)) < base; ++s) {
        if (value > cutoff || (value == cutoff && d > cutlim)) overflow = true;
        else value = value * base + d;
    }
    if (end) *end = (char *)s;
    if (overflow) {
        errno = ERANGE;
        if (!sign) return ULONG_MAX;
        return negative ? (unsigned long)LONG_MIN : LONG_MAX;
    }
    return negative ? 0UL - value : value;
}
long strtol(const char *s, char **end, int base) { return (long)parse(s, end, base, true); }
unsigned long strtoul(const char *s, char **end, int base) { return parse(s, end, base, false); }
int atoi(const char *s) { return (int)strtol(s, NULL, 10); }

int optind, opterr, optopt;
char *optarg;

int getopt(int argc, char *const argv[], const char *spec) {
    static const char *next;
    optarg = NULL;
    if (!optind) { optind = 1; next = NULL; }
    if (!next || !*next) {
        if (optind >= argc || argv[optind][0] != '-' || !argv[optind][1]) return -1;
        next = argv[optind++] + 1;
        if (!strcmp(next, "-")) { next = NULL; return -1; }
    }
    optopt = (unsigned char)*next++;
    const char *p = strchr(spec, optopt);
    if (optopt == ':' || !p) {
        if (opterr && spec[0] != ':') warnx("illegal option -- %c", optopt);
        return '?';
    }
    if (p[1] == ':') {
        if (*next) optarg = (char *)next;
        else if (optind < argc) optarg = argv[optind++];
        else {
            if (spec[0] == ':') return ':';
            if (opterr) warnx("option requires an argument -- %c", optopt);
            return '?';
        }
        next = NULL;
    }
    return optopt;
}

// The utilities use ASCII strings, characters and 32-bit integer fields.
// Unsupported format specifiers fail instead of consuming guessed arguments.
static int format(FILE *f, const char *fmt, va_list ap) {
    int count = 0;
    while (*fmt) {
        if (*fmt != '%') {
            if (fputc(*fmt++, f) == EOF) return -1;
            ++count;
            continue;
        }
        ++fmt;
        int width = 0;
        while (isdigit(*fmt)) {
            width = width * 10 + *fmt++ - '0';
            if (width > 1024) return result(-EOVERFLOW);
        }
        int length = (*fmt == 'l' || *fmt == 'z') ? *fmt++ : 0;
        char buf[12], *p = buf + sizeof buf;
        const char *field;
        size_t len;
        if (*fmt == 's') {
            field = va_arg(ap, const char *);
            len = strlen(field);
        } else if (*fmt == 'c' || *fmt == '%') {
            buf[0] = *fmt == 'c' ? (char)va_arg(ap, int) : '%';
            field = buf;
            len = 1;
        } else if (*fmt == 'd' || *fmt == 'i' || *fmt == 'u' || *fmt == 'x') {
            unsigned v, base = *fmt == 'x' ? 16 : 10;
            bool negative = false;
            if (*fmt == 'd' || *fmt == 'i') {
                long d = length == 'l' ? va_arg(ap, long) : va_arg(ap, int);
                negative = d < 0;
                v = negative ? 0u - (unsigned)d : (unsigned)d;
            } else {
                v = length == 'l' ? va_arg(ap, unsigned long) :
                    length == 'z' ? va_arg(ap, size_t) : va_arg(ap, unsigned);
            }
            do {
                *--p = "0123456789abcdef"[v % base];
                v /= base;
            } while (v);
            if (negative) *--p = '-';
            field = p;
            len = (size_t)(buf + sizeof buf - p);
        } else return result(-EINVAL);
        ++fmt;
        while (width > (int)len) {
            if (fputc(' ', f) == EOF) return -1;
            --width;
            ++count;
        }
        for (size_t i = 0; i < len; ++i) {
            if (fputc(field[i], f) == EOF) return -1;
            ++count;
        }
    }
    return count;
}

int printf(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int rc = format(stdout, fmt, ap);
    va_end(ap);
    return rc;
}
int fprintf(FILE *f, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int rc = format(f, fmt, ap);
    va_end(ap);
    return rc;
}

static const char *message(int n) {
    switch (n) {
    case M_EPERM: return "Operation not permitted";
    case ENOENT: return "No such file or directory";
    case EBADF: return "Bad file descriptor";
    case M_EBUSY: return "Device busy";
    case M_EACCES: return "Permission denied";
    case ENOMEM: return "Cannot allocate memory";
    case M_ENODEV: return "Device not configured";
    case M_ENOTDIR: return "Not a directory";
    case M_EISDIR: return "Is a directory";
    case EINVAL: return "Invalid argument";
    case M_EMFILE: return "Too many open files";
    case M_EFBIG: return "File too large";
    case M_ENOSPC: return "No space left on device";
    case M_EROFS: return "Read-only file system";
    case EPIPE: return "Broken pipe";
    case ENAMETOOLONG: return "File name too long";
    case EOVERFLOW: return "Line too long";
    case EIO: return "Input/output error";
    default: return NULL;
    }
}

static void diagnostic(bool explain, const char *fmt, va_list ap) {
    int saved = errno;
    fflush(stdout);
    fprintf(stderr, "%s", getprogname());
    if (fmt) {
        fputs(": ", stderr);
        format(stderr, fmt, ap);
    }
    if (explain) {
        const char *text = message(saved);
        if (text) fprintf(stderr, ": %s", text);
        else fprintf(stderr, ": error %d", saved);
    }
    fputc('\n', stderr);
    errno = saved;
}

void warn(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    diagnostic(true, fmt, ap);
    va_end(ap);
}
void warnx(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    diagnostic(false, fmt, ap);
    va_end(ap);
}
_Noreturn void err(int code, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    diagnostic(true, fmt, ap);
    va_end(ap);
    exit(code);
}
_Noreturn void errx(int code, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    diagnostic(false, fmt, ap);
    va_end(ap);
    exit(code);
}
