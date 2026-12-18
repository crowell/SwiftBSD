// FreeBSD 15.2 getrandom flag combinations, LP64 argument truncation and
// empty and invalid requests. The ATF suite checks the random data itself.
#include <sys/types.h>
#include <sys/random.h>
#include <sys/syscall.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "getrandom line %d (%s) errno %d\n", __LINE__, #expr, errno); \
    return 1; } } while (0)

int
main(void)
{
    unsigned char buffer[65];
    for (unsigned flags = 0; flags <= (GRND_NONBLOCK | GRND_RANDOM | GRND_INSECURE); ++flags) {
        buffer[64] = 42;
        CHECK(getrandom(NULL, 0, flags) == 0);
        CHECK(getrandom(buffer, 64, flags) == 64 && buffer[64] == 42);
    }
    CHECK(getrandom(NULL, 0, 8) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_getrandom, NULL, SIZE_MAX, 0) == -1 && errno == EINVAL);
    CHECK(syscall(SYS_getrandom, buffer, 1, 0xffffffff00000000ULL) == 1);
    puts("getrandom probe passed");
    return 0;
}
