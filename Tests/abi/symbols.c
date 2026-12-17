// Only read-only kernel identity data are exported on SwiftBSD.
#include <sys/types.h>
#include <sys/param.h>
#include <sys/linker.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "symbols line %d: %s errno %d\n", __LINE__, #x, errno); return 1; } } while (0)
#define ERR(x, e) CHECK((x) == -1 && errno == (e))
_Static_assert(sizeof(struct kld_sym_lookup) == 32, "unexpected kld_sym_lookup ABI");

int main(void)
{
    int kernel = kldnext(0);
    CHECK(kernel > 0);
    struct kld_sym_lookup info = {.version = 1};
    ERR(kldsym(kernel, KLDSYM_LOOKUP, NULL), EFAULT);
    ERR(kldsym(kernel, KLDSYM_LOOKUP, &info), EINVAL);
    info.version = sizeof(info);
    ERR(kldsym(kernel, 0, &info), EINVAL);
    ERR(kldsym(kernel, KLDSYM_LOOKUP, &info), EFAULT);
    char *names[] = {"osreldate", "ostype", "osrelease", "version"};
    size_t sizes[] = {4, 8, 32, 256};
    for (int i = 0; i < 4; i++) {
        info.symname = names[i];
        CHECK(kldsym(0, KLDSYM_LOOKUP, &info) == 0);
        CHECK(info.symvalue && info.symsize == sizes[i]);
        unsigned long address = info.symvalue;
        info.symvalue = info.symsize = 0;
        CHECK(kldsym(kernel, KLDSYM_LOOKUP, &info) == 0);
        CHECK(info.symvalue == address && info.symsize == sizes[i]);
        CHECK(info.symname == names[i] && info.version == sizeof(info));
    }
    ERR(kldsym(INT_MAX, KLDSYM_LOOKUP, &info), ENOENT);
    info.symname = "no_such_identity_for_symbols_test";
    info.symvalue = info.symsize = 123;
    ERR(kldsym(0, KLDSYM_LOOKUP, &info), ENOENT);
    CHECK(info.symvalue == 123 && info.symsize == 123);
    puts("symbols probe passed");
    return 0;
}
