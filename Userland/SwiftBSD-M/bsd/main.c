// Multicall dispatch modelled on FreeBSD /rescue. All utility invocations
// enter here unprivileged with private argc, argv and an R9-relative BSS.
#include "bsd.h"
#include "../user.h"
#include "native_path.h"
#define CMD(name) extern int name##_main(int, char **);
#include "commands.def"
#undef CMD
static const struct { const char *name; int (*main)(int, char **); } commands[] = {
    { "[", test_main },
#define CMD(name) { #name, name##_main },
#include "commands.def"
#undef CMD
};
#define COUNT (sizeof commands / sizeof commands[0])

int m_absolute(const char *path, char *dest) {
    char cwd[PATH_MAX];
    if (!path || !dest) return -M_EFAULT;
    if (*path == '/') return native_path("/", path, dest);
    int rc = m_call(M_SYS_GETCWD, (unsigned)cwd, 0, 0);
    return rc ? rc : native_path(cwd, path, dest);
}

int m_dir(const char *path, unsigned index, char *name) {
    unsigned n = strlen(path);
    if (n > M_PATH_MAX || index > 0xffff) return -M_EINVAL;
    return m_call(M_SYS_DIR, (unsigned)path, (index << 16) | n, (unsigned)name);
}

static const char *leaf(const char *s) {
    const char *slash = strrchr(s, '/');
    return slash ? slash + 1 : s;
}

__attribute__((section(".text.native"), noreturn))
void native_start(int argc, char **argv) {
    if ((m_thread_control() & 3u) != 3u) m_exit(125); // unprivileged, using PSP
    const char *name = leaf(argv[0]);
    if (!strcmp(name, "rescue")) {
        if (argc == 1 || !strcmp(argv[1], "--list")) {
            bsd_init(name);
            if (argc == 1) puts("usage: rescue command [args ...] | rescue --list");
            for (unsigned i = 0; i < COUNT; ++i) puts(commands[i].name);
            exit(0);
        }
        ++argv;
        --argc;
        name = leaf(argv[0]);
    }
    bsd_init(argv[0]);
    for (unsigned i = 0; i < COUNT; ++i)
        if (!strcmp(commands[i].name, name)) exit(commands[i].main(argc, argv));
    errx(127, "no such rescue utility");
}
