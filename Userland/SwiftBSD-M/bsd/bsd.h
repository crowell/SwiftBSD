// Freestanding C interfaces used by the native SwiftBSD-M utilities.
// All mutable libc state belongs to one process, including getopt and errno.
#pragma once
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
#include <limits.h>
#include <stdarg.h>
#include "mabi.h"

void bsd_init(const char *argv0);
const char *getprogname(void);
_Noreturn void exit(int);

extern int errno;
#define ENOENT M_ENOENT
#define EINVAL M_EINVAL
#define ENOMEM M_ENOMEM
#define EBADF M_EBADF
#define EIO M_EIO
#define EPIPE 32
#define ERANGE 34
#define EOVERFLOW 84
#define ENAMETOOLONG M_ENAMETOOLONG
#define PATH_MAX (M_PATH_MAX + 1)
#define EXIT_SUCCESS 0
#define EXIT_FAILURE 1
#define STDIN_FILENO 0
#define STDOUT_FILENO 1
#define STDERR_FILENO 2
#define O_RDONLY 0
#define O_WRONLY 1
#define O_APPEND 8
#define O_CREAT 0x200
#define O_TRUNC 0x400

typedef int ssize_t;
typedef int pid_t;
struct iovec { void *iov_base; size_t iov_len; };
ssize_t read(int, void *, size_t);
ssize_t write(int, const void *, size_t);
ssize_t writev(int, const struct iovec *, int);
int open(const char *, int, ...);
int close(int);
int unlink(const char *);
pid_t getpid(void);

size_t strlen(const char *);
int strcmp(const char *, const char *);
int strncmp(const char *, const char *, size_t);
char *strchr(const char *, int);
char *strrchr(const char *, int);
char *strstr(const char *, const char *);
char *strsep(char **, const char *);
char *strcpy(char *, const char *);
size_t strlcpy(char *, const char *, size_t);
int memcmp(const void *, const void *, size_t);
void *memcpy(void *, const void *, size_t);
void *memmove(void *, const void *, size_t);
void *memset(void *, int, size_t);
void *memchr(const void *, int, size_t);
int atoi(const char *);
long strtol(const char *, char **, int);
unsigned long strtoul(const char *, char **, int);

static inline int isspace(int c) { return c == ' ' || (c >= '\t' && c <= '\r'); }
static inline int isdigit(int c) { return c >= '0' && c <= '9'; }
static inline int isupper(int c) { return c >= 'A' && c <= 'Z'; }
static inline int islower(int c) { return c >= 'a' && c <= 'z'; }
static inline int isalpha(int c) { return isupper(c) || islower(c); }
static inline int isalnum(int c) { return isalpha(c) || isdigit(c); }
static inline int isprint(int c) { return c >= 32 && c < 127; }
static inline int tolower(int c) { return isupper(c) ? c + 32 : c; }
static inline int toupper(int c) { return islower(c) ? c - 32 : c; }

extern int optind, opterr, optopt;
extern char *optarg;
int getopt(int, char *const[], const char *);

#define EOF (-1)
#define BUFSIZ 128
#define IOV_MAX 16
typedef struct bsd_file FILE;
extern FILE *stdin, *stdout, *stderr;
FILE *fopen(const char *, const char *);
FILE *fdopen(int, const char *);
int fclose(FILE *);
int fileno(FILE *);
int feof(FILE *);
int ferror(FILE *);
void clearerr(FILE *);
int fflush(FILE *);
void setbuf(FILE *, char *);
int fgetc(FILE *);
int fputc(int, FILE *);
int getchar(void);
int putchar(int);
#define getc(f) fgetc(f)
#define putc(c,f) fputc(c,f)
int puts(const char *);
int fputs(const char *, FILE *);
char *fgets(char *, int, FILE *);
// Includes newline, always NUL terminates. EOF returns 0, errors return -1.
int readline(FILE *, char *, size_t);

#define PRINTF_LIKE(n) __attribute__((format(printf, n, n + 1)))
int printf(const char *, ...) PRINTF_LIKE(1);
int fprintf(FILE *, const char *, ...) PRINTF_LIKE(2);
void warn(const char *, ...) PRINTF_LIKE(1);
void warnx(const char *, ...) PRINTF_LIKE(1);
_Noreturn void err(int, const char *, ...) PRINTF_LIKE(2);
_Noreturn void errx(int, const char *, ...) PRINTF_LIKE(2);

// Resolve the path against the process cwd without opening it.
// dest must be a separate PATH_MAX-byte buffer. Returns 0 or -M_E*.
int m_absolute(const char *path, char *dest);
