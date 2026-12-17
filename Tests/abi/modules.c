// Compare startup kernel and module discovery via the release's LP64 structs.
#include <sys/types.h>
#include <sys/param.h>
#include <sys/linker.h>
#include <sys/module.h>
#include <errno.h>
#include <limits.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "modules line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

_Static_assert(sizeof(struct kld_file_stat) == 2080, "LP64 file ABI");
_Static_assert(sizeof(struct module_stat) == 1048, "LP64 module ABI");

int
main(void)
{
    struct kld_file_stat file = { .version = sizeof(file) };
    struct module_stat module = { .version = sizeof(module) };
    int kernel = kldnext(0);
    CHECK(kernel > 0 && kldstat(kernel, &file) == 0);
    CHECK(file.id == kernel && file.refs > 0 && file.size > 0);
    CHECK(file.name[0] && kldfind(file.name) == kernel);
    CHECK(file.pathname[0] && kldfind(file.pathname) == kernel);
    CHECK(kldnext(kernel) >= 0 && kldfirstmod(kernel) > 0);
    int first = kldfirstmod(kernel);
    CHECK(modstat(first, &module) == 0 && module.version == sizeof(module));
    CHECK(module.refs > 0 && module.id == first && module.name[0] && modfind(module.name) == first);
    CHECK(modfnext(first) > 0 && modfnext(first) != first);
    int global = modnext(0);
    CHECK(global > 0 && modnext(global) > 0 && modnext(global) != global);
    CHECK(modstat(global, &module) == 0 && module.id == global);
    CHECK(modfind(module.name) == global);

    // The older kld_file_stat ends before pathname. Do not overwrite it.
    file.version = offsetof(struct kld_file_stat, pathname);
    file.pathname[0] = '!';
    CHECK(kldstat(kernel, &file) == 0 && file.pathname[0] == '!');
    file.version = module.version = 1;
    CHECK(kldstat(kernel, &file) == -1 && errno == EINVAL);
    CHECK(modstat(first, &module) == -1 && errno == EINVAL);
    CHECK(kldnext(INT_MAX) == -1 && errno == ENOENT);
    CHECK(kldfirstmod(0) == -1 && errno == ENOENT);
    CHECK(kldfind("nosuch-file-for-modules-test") == -1 && errno == ENOENT);
    CHECK(modnext(INT_MAX) == -1 && errno == ENOENT);
    CHECK(modfnext(0) == -1 && errno == ENOENT);
    CHECK(modfind("nosuch-module-for-modules-test") == -1 && errno == ENOENT);
    puts("modules probe passed");
    return 0;
}
