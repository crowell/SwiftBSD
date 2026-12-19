/* Identical transport tests run natively and under each architecture's EFI. */
#include "SwiftBSDDrivers.h"
#ifdef DRIVER_EFI
#include "efi.h"
#else
#include <stdio.h>
#endif

#define CHECK(condition) do { if (!(condition)) return __LINE__; } while (0)

static unsigned reads, delays, writes, last_value, last_offset, last_width;
static int fault;
static long long sample(unsigned long long context, unsigned offset)
{
    ++reads;
    if (context != 0x1234567887654321ULL)
        return -22;
    if (fault)
        return fault;
    if (offset == 0x28)
        return 0xabcd1234u;
    if (offset != 0x24)
        return -5;
    return reads == 3 ? 0x85 : 0x04;
}

static long long removed(unsigned long long context, unsigned offset)
{
    (void)context;
    (void)offset;
    return 0xffffffffu;
}

static int store(unsigned long long context, unsigned offset, unsigned width, unsigned value)
{
    if (context != 0x1234567887654321ULL)
        return -22;
    ++writes;
    if (offset == 8 && width != 1)
        return -5;
    if (offset == 12 && value != 0x44332211)
        return -5;
    last_offset = offset;
    last_width = width;
    last_value = value;
    return fault;
}

static int delay(unsigned long long context, unsigned microseconds)
{
    ++delays;
    if (context != 0x1234567887654321ULL || microseconds != 10)
        return -22;
    return delays == 4 ? -6 : 0;
}

static int wireless(void)
{
    SBDDriverIO io = {0x1234567887654321ULL, 0x2c, sample, store, delay};
    CHECK(sbd_iwl_hw_revision(io) == 0xabcd1234LL && reads == 1);
    io.read32 = removed;
    CHECK(sbd_iwl_hw_revision(io) == -5);
    io.read32 = sample;
    io.bar_size--;
    CHECK(sbd_iwl_hw_revision(io) == -22 && reads == 1);
    io.bar_size++;
    reads = 0;
    CHECK(sbd_iwl_poll(io, 0x24, 1, 1, 30) == 0 && reads == 3 && delays == 2);
    reads = delays = 0;
    CHECK(sbd_iwl_poll(io, 0x24, 1, 1, 20) == -60 && reads == 2 && delays == 2);
    CHECK(sbd_iwl_poll(io, 0x24, 2, 2, 30) == -6 && reads == 4 && delays == 4);
    CHECK(sbd_iwl_poll(io, 0xfffffffcu, 0, 1, 10) == -22 && reads == 4);
    CHECK(sbd_iwl_poll(io, 0x25, 0, 1, 10) == -22 && reads == 4);
    CHECK(sbd_iwl_write(io, 8, 1, 0x42) == 0 && last_width == 1 && last_value == 0x42);
    CHECK(sbd_iwl_write(io, 8, 1, 256) == -22 && writes == 1);
    CHECK(sbd_iwl_write(io, 0x28, 8, 0) == -22 && writes == 1);
    CHECK(sbd_iwl_write(io, 12, 8, 0x8877665544332211ULL) == 0 && writes == 3 &&
          last_offset == 16 && last_width == 4 && last_value == 0x88776655u);
    fault = -6;
    CHECK(sbd_iwl_write(io, 12, 8, 0x8877665544332211ULL) == -6 && writes == 4);
    CHECK(sbd_iwl_poll(io, 0x24, 0, 1, 30) == -6 && reads == 5 && delays == 4);
    io.delay = 0;
    CHECK(sbd_iwl_poll(io, 0x24, 0, 1, 30) == -22 && reads == 5);
    return 0;
}

static unsigned exchanges;
static SBDAuxPacket exchange(unsigned long long context, SBDAuxPacket request, unsigned limit)
{
    ++exchanges;
    /* DPCD 0x202, native read of 6 bytes, no I2C MOT. */
    if (request.length != 4 || request.word0 != 0x90020205 ||
        request.word1 || request.word2 || request.word3 || request.word4 || limit != 7)
        return (SBDAuxPacket){ .error = -22 };
    switch (context) {
    case 1: return (SBDAuxPacket){ .word0 = 0x00777701, .word1 = 0x0049ea00, .length = 7 };
    case 2: return (SBDAuxPacket){ .word0 = 0x00770001, .length = 7 };
    case 3: return (SBDAuxPacket){ .word0 = 0x00777700, .length = 7 };
    case 4: return (SBDAuxPacket){ .word0 = 0x20000000, .length = 1 };
    case 5: return (SBDAuxPacket){ .word0 = 0x10000000, .length = 1 };
    case 6: return (SBDAuxPacket){ .length = 6 };
    case 7: return (SBDAuxPacket){ .length = 8 };
    default: return (SBDAuxPacket){ .error = -60 };
    }
}

static int graphics(void)
{
    SBDAuxBus bus = {1, exchange};
    CHECK(sbd_i915_link_status(bus, 3).error == -22 && exchanges == 0);
    SBDLinkStatus status = sbd_i915_link_status(bus, 4);
    CHECK(!status.error && status.channel_equalized && status.clock_recovered);
    CHECK(status.adjust == 0x1a120811);
    bus.context = 2;
    CHECK(sbd_i915_link_status(bus, 2).channel_equalized);
    status = sbd_i915_link_status(bus, 4);
    CHECK(!status.error && !status.channel_equalized && !status.clock_recovered);
    bus.context = 3;
    status = sbd_i915_link_status(bus, 4);
    CHECK(!status.error && !status.channel_equalized && status.clock_recovered);
    bus.context = 4;
    CHECK(sbd_i915_link_status(bus, 1).error == -35);
    for (bus.context = 5; bus.context < 8; ++bus.context)
        CHECK(sbd_i915_link_status(bus, 1).error == -5);
    CHECK(sbd_i915_link_status(bus, 1).error == -60);
    bus.transfer = 0;
    CHECK(sbd_i915_link_status(bus, 4).error == -45 && exchanges == 9);
    return 0;
}

static int check(void)
{
    CHECK(sbd_driver_match(0x8086, 0x5912, 0, 0, 3) == SBD_DRIVER_I915);
    CHECK(sbd_driver_match(0x8086, 0x5912, 0, 0, 2) == SBD_DRIVER_NONE);
    CHECK(sbd_driver_match(0x8086, 0x2723, 0, 0, 2) == SBD_DRIVER_IWLWIFI);
    CHECK(sbd_driver_match(0x8086, 0x095a, 0, 0x5f10, 2) == SBD_DRIVER_IWLWIFI);
    CHECK(sbd_driver_match(0x8086, 0x095a, 0, 0x7777, 2) == SBD_DRIVER_NONE);
    CHECK(sbd_driver_match(0x8086, 0x4232, 0, 0x1201, 2) == SBD_DRIVER_NONE);
    CHECK(sbd_driver_match(0x1234, 0x2723, 0, 0, 2) == SBD_DRIVER_NONE);
    int rc = wireless();
    return rc ? rc : graphics();
}

#ifdef DRIVER_EFI
Status efi_main(void *image, SystemTable *system)
{
    (void)image;
    int failure = check();
    if (system->console)
        system->console->print(system->console, failure ? L"FAIL driver contracts\r\n" :
                                L"PASS i915 AUX and iwlwifi CSR contracts\r\n");
    system->runtime->reset(2, 0, 0, 0);
    return failure;
}
#else
int main(void)
{
    int failure = check();
    if (failure)
        fprintf(stderr, "Driver contract failed at line %d\n", failure);
    else
        puts("PASS FreeBSD PCI recognition, i915 AUX and iwlwifi CSR contracts");
    return failure != 0;
}
#endif
