// Require actual user-mode PC samples, then ensure disabling stops writes.
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

static volatile uint16_t counts[8192];
static volatile unsigned value;

__attribute__((noinline)) static void
busy(void)
{
    for (unsigned i = 0; i < 5000000; ++i)
        value += i;
}

static unsigned
samples(void)
{
    unsigned total = 0;
    for (unsigned i = 0; i < sizeof(counts) / sizeof(*counts); ++i)
        total += counts[i];
    return total;
}

int
main(void)
{
    uintptr_t base = (uintptr_t)busy & ~(uintptr_t)4095;
    if (profil((char *)counts, sizeof(counts), base, 65537) != -1 || errno != EINVAL)
        return 1;
    if (profil((char *)counts, sizeof(counts), base, 32768) != 0)
        return 1;
    for (int i = 0; i < 8 && samples() == 0; i++)
        busy();
    if (profil(NULL, 0, 0, 0) != 0)
        return 1;
    unsigned total = samples();
    busy();
    if (!total || samples() != total)
        return 1;
    puts("profil probe passed");
    return 0;
}
