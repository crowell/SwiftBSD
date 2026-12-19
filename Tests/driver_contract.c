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

#ifdef DRIVER_TEST_AX200
#include "ax200_sample.inc"
#endif

static void put32(unsigned char *p, unsigned value)
{
    for (unsigned i = 0; i < 4; ++i)
        p[i] = (unsigned char)(value >> (i * 8));
}

static int firmware(void)
{
    /* Intentionally misalign the image and exercise TLV payload padding. */
    static unsigned char fixture[1 + 144 + 4096 * 8];
    unsigned char *b = fixture + 1;
    put32(b + 4, 0x0a4c5749);
    put32(b + 72, 77);
    put32(b + 76, 42);
    put32(b + 88, 29);  /* API_CHANGES_SET, bitmap word zero */
    put32(b + 92, 8);
    put32(b + 100, 1u << 20);
    put32(b + 104, 27); /* NUM_OF_CPU */
    put32(b + 108, 4);
    put32(b + 112, 2);
    put32(b + 116, 32); /* PAGING */
    put32(b + 120, 4);
    put32(b + 124, 4096);
    put32(b + 128, 19); /* SEC_RT, three bytes plus padding */
    put32(b + 132, 7);
    put32(b + 136, 0x400000);
    put32(b + 140, 0xdeadbeef);
    SBDFirmwareInfo info = sbd_iwl_firmware(b, 144);
    CHECK(!info.error && info.api == 77 && info.build == 42);
    CHECK(info.cpu_count == 2 && info.paging_bytes == 4096);
    CHECK(info.runtime_sections == 1 && info.runtime_bytes == 3 && !info.ignored_tlvs);

    CHECK(sbd_iwl_firmware(0, 144).error == -22);
    CHECK(sbd_iwl_firmware(b, 87).error == -22);
    CHECK(sbd_iwl_firmware(b, 140).error == -22);
    CHECK(sbd_iwl_firmware(b, 143).error == -22);
    CHECK(sbd_iwl_firmware(b, (4 << 20) + 4).error == -7);
    b[4] ^= 1;
    CHECK(sbd_iwl_firmware(b, 144).error == -22);
    b[4] ^= 1;
    b[72] = 76;
    CHECK(sbd_iwl_firmware(b, 144).error == -45);
    b[72] = 77;
    put32(b + 112, 3);
    CHECK(sbd_iwl_firmware(b, 144).error == -22);
    put32(b + 112, 2);
    put32(b + 124, 4097);
    CHECK(sbd_iwl_firmware(b, 144).error == -22);
    put32(b + 124, 4096);
    put32(b + 132, 0xffffffff);
    CHECK(sbd_iwl_firmware(b, 144).error == -22);
    put32(b + 132, 3);
    CHECK(sbd_iwl_firmware(b, 140).error == -22);
    put32(b + 132, 7);
    put32(b + 136, 0xffffffff);
    CHECK(sbd_iwl_firmware(b, 144).error == -22);
    put32(b + 136, 0x400000);

    /* Unknown empty records must advance and be counted within a budget. */
    SBDFirmwareInfo unknown = sbd_iwl_firmware(b, 144 + 4092 * 8);
    CHECK(!unknown.error && unknown.ignored_tlvs == 4092);
    CHECK(sbd_iwl_firmware(b, 144 + 4093 * 8).error == -7);
    put32(b + 144, 27); /* Duplicate NUM_OF_CPU */
    put32(b + 148, 4);
    put32(b + 152, 2);
    CHECK(sbd_iwl_firmware(b, 156).error == -22);
    put32(b + 144, 36); /* FW_VERSION */
    put32(b + 148, 12);
    put32(b + 152, 77);
    put32(b + 156, 42);
    CHECK(!sbd_iwl_firmware(b, 164).error);
    put32(b + 160, 256);
    CHECK(sbd_iwl_firmware(b, 164).error == -22);
    for (unsigned i = 1; i <= 64; ++i) {
        unsigned char *field = b + 128 + 16 * i;
        put32(field, 24); /* SECURE_SEC_RT */
        put32(field + 4, 8);
        put32(field + 8, 0x400000 + i * 4);
    }
    SBDFirmwareInfo full = sbd_iwl_firmware(b, 128 + 64 * 16);
    CHECK(!full.error && full.runtime_sections == 64 && full.runtime_bytes == 255);
    CHECK(sbd_iwl_firmware(b, 128 + 65 * 16).error == -7);
#ifdef DRIVER_TEST_AX200
    SBDFirmwareInfo sample = sbd_iwl_firmware(ax200, sizeof(ax200) - 1);
    CHECK(!sample.error && sample.api == 77 && sample.build == 0x0b4c06ad);
    CHECK(sample.cpu_count == 2 && sample.flags == 0xfbfb4b7f && sample.scan_channels == 67);
    CHECK(sample.paging_bytes == 0x8f000 && sample.ignored_tlvs == 116);
    CHECK(sample.runtime_sections == 48 && sample.runtime_bytes == 1349748);
#endif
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

static unsigned probes;
static SBDAuxPacket receiver(unsigned long long mode, SBDAuxPacket request, unsigned limit)
{
    unsigned header = ++probes == 1 ? 0x9000000e : 0x9022000e;
    if (probes > 2 || request.length != 4 || request.word0 != header ||
        request.word1 || request.word2 || request.word3 || request.word4 || limit != 16)
        return (SBDAuxPacket){ .error = -22 };
    if (probes == 1) {
        switch (mode) {
        case 0: /* DP 1.2, HBR2, four lanes and a downstream port */
            return (SBDAuxPacket){ .word0 = 0x001214c4, .word1 = 0x40000100, .length = 16 };
        case 7: return (SBDAuxPacket){ .word0 = 0x10000000, .length = 1 };
        case 8: return (SBDAuxPacket){ .word0 = 0x000014c4, .length = 16 };
        case 9: return (SBDAuxPacket){ .word0 = 0x001214c3, .length = 16 };
        case 10: return (SBDAuxPacket){ .word0 = 0x001400c4, .length = 16 };
        case 11: /* DP 1.0, reserved feature bits must be ignored */
            return (SBDAuxPacket){ .word0 = 0x001006c1, .word1 = 0xc0000000, .length = 16 };
        default:
            return (SBDAuxPacket){ .word0 = 0x00121404, .word3 = 0x80, .length = 16 };
        }
    }
    switch (mode) {
    case 1: return (SBDAuxPacket){ .word0 = 0x00110a02, .length = 16 };
    case 2: return (SBDAuxPacket){ .word0 = 0x00141ec2, .word1 = 0xc0000100, .length = 16 };
    case 3: return (SBDAuxPacket){ .word0 = 0x00120a01, .length = 16 };
    case 4: return (SBDAuxPacket){ .word0 = 0x00141ec2, .length = 15 };
    case 5: return (SBDAuxPacket){ .word0 = 0x20000000, .length = 1 };
    case 6: return (SBDAuxPacket){ .error = -60 };
    default: return (SBDAuxPacket){ .error = -22 };
    }
}

static int receivers(void)
{
    unsigned flags = SBD_DP_ENHANCED_FRAME | SBD_DP_FAST_TRAINING | SBD_DP_TPS3 | SBD_DP_BRANCH;
    for (unsigned mode = 0; mode < 12; ++mode) {
        probes = 0;
        SBDReceiverCaps caps = sbd_i915_receiver_caps((SBDAuxBus){mode, receiver});
        CHECK(probes == (mode >= 1 && mode <= 6 ? 2u : 1u));
        switch (mode) {
        case 0:
        case 1: /* Lower extension revision must preserve base data. */
            CHECK(!caps.error && caps.revision == 0x12 && caps.max_lanes == 4);
            CHECK(caps.max_8b10b_rate_khz == 540000 && caps.flags == (mode ? 0u : flags));
            break;
        case 2:
            CHECK(!caps.error && caps.revision == 0x14 && caps.max_lanes == 2);
            CHECK(caps.max_8b10b_rate_khz == 810000 && caps.flags == (flags | SBD_DP_TPS4));
            break;
        case 3: /* Same revision with different data takes precedence. */
            CHECK(!caps.error && caps.revision == 0x12 && caps.max_lanes == 1);
            CHECK(caps.max_8b10b_rate_khz == 270000 && caps.flags == 0);
            break;
        case 5: CHECK(caps.error == -35); break;
        case 6: CHECK(caps.error == -60); break;
        case 10: CHECK(caps.error == -45); break;
        case 11:
            CHECK(!caps.error && caps.revision == 0x10 && caps.max_lanes == 1);
            CHECK(caps.max_8b10b_rate_khz == 162000 && caps.flags == 0);
            break;
        default: CHECK(caps.error == -5); break;
        }
        if (caps.error)
            CHECK(!caps.revision && !caps.max_lanes && !caps.max_8b10b_rate_khz && !caps.flags);
    }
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
    if (!rc)
        rc = firmware();
    if (!rc)
        rc = graphics();
    return rc ? rc : receivers();
}

#ifdef DRIVER_EFI
Status efi_main(void *image, SystemTable *system)
{
    (void)image;
    int failure = check();
    if (system->console)
        system->console->print(system->console, failure ? L"FAIL driver contracts\r\n" :
                                L"PASS i915 AUX and iwlwifi CSR/TLV contracts\r\n");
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
        puts("PASS FreeBSD PCI recognition, i915 AUX and iwlwifi CSR/TLV contracts");
    return failure != 0;
}
#endif
