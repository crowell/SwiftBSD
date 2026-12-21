// Seeed Studio XIAO nRF52840 Sense, U3. P1.08 supplies the LSM6DS3TR-C.
// Private TWIM1 on P0.07/P0.27 leaves TWIM0 (D4/D5) and SPI available.
// https://www.st.com/resource/en/datasheet/lsm6ds3tr-c.pdf
#include "imu.h"
#include "mabi.h"
#include <stdint.h>

#if defined(__arm__) && !defined(XIAO)
// MPS2 has no IMU. Never synthesize motion.
int imu_start(void) { return -M_ENODEV; }
void imu_stop(void) {}
int imu_active(void) { return 0; }
unsigned imu_info(unsigned index) { (void)index; return 0; }
int imu_sample(int *values) { (void)values; return -M_ENODEV; }
#else

enum { WHO = 0x0f, CTRL1_XL = 0x10, CTRL2_G = 0x11, CTRL3_C = 0x12,
       STATUS = 0x1e, OUTX_L_G = 0x22 };
static int active;
static unsigned identity, status, address, stage, bus;

unsigned imu_info(unsigned index) {
    if (index == 0) return address;
    if (index == 1) return identity;
    if (index == 2) return status;
    return index == 3 ? stage : bus;
}

#ifdef XIAO
#include "platform.h"
#define REG(addr) (*(volatile uint32_t *)(addr))
#define TWIM(off) REG(0x40004000u + (off))
#define P0(off) REG(0x50000000u + (off))
#define P0_CONFIG(pin) REG(0x50000700u + 4 * (pin))
#define P1(off) REG(0x50000300u + (off))
enum { SCL = 27, SDA = 7, POWER = 8 };

// EasyDMA must not reference the caller's stack, even on a STOP timeout.
_Alignas(4) static uint8_t tx[2], rx[12];

static void imu_power(int on) {
    TWIM(0x500) = 0;
    if (on) {
        P1(0x50c) = 1u << POWER;
        P1(0x700 + 4 * POWER) = (3u << 8) | 1; // H0H1, output with readback
        P1(0x508) = 1u << POWER;
        P0_CONFIG(SCL) = P0_CONFIG(SDA) = (6u << 8) | 12; // S0D1, pull-up
        TWIM(0x308) = ~0u;
        TWIM(0x508) = SCL;
        TWIM(0x50c) = SDA;
        TWIM(0x524) = 0x01980000; // 100 kHz
        TWIM(0x588) = address;
        TWIM(0x534) = (uintptr_t)rx;
        TWIM(0x544) = (uintptr_t)tx;
        TWIM(0x540) = TWIM(0x550) = 0; // no EasyDMA lists
    } else {
        TWIM(0x508) = TWIM(0x50c) = ~0u;
        P0_CONFIG(SCL) = P0_CONFIG(SDA) = 2; // no back-power through pull-ups
        P1(0x50c) = 1u << POWER;
    }
}

// If the controller cannot complete the identity read, recover a stuck
// transaction and retry on the same private wires using open-drain GPIO.
// Never drive either bus line high. Leave interrupts enabled throughout.
static void pause_line(void) {
    for (unsigned i = 0; i < 110; ++i) __asm__ volatile("nop");
}
static void line(unsigned pin, unsigned high) {
    P0(high ? 0x508 : 0x50c) = 1u << pin;
    pause_line();
}
static unsigned input(unsigned pin) { return (P0(0x510) >> pin) & 1; }
static int clock_high(void) {
    line(SCL, 1);
    for (unsigned i = 0; i < 1000; ++i)
        if (input(SCL)) return 1;
    return 0;
}
static void stop_bus(void) {
    line(SCL, 0);
    line(SDA, 0);
    clock_high();
    line(SDA, 1);
}
static void recover(void) {
    TWIM(0x500) = 0;
    TWIM(0x508) = TWIM(0x50c) = ~0u;
    P0(0x508) = (1u << SCL) | (1u << SDA);
    P0_CONFIG(SCL) = P0_CONFIG(SDA) = (6u << 8) | 13;
    pause_line();
    bus |= 0x80;
    for (unsigned i = 0; i < 9 && !input(SDA); ++i) {
        line(SCL, 0);
        if (!clock_high()) break;
    }
    stop_bus();
}
static int start_bus(void) {
    line(SDA, 1);
    if (!clock_high() || !input(SDA)) return 0;
    line(SDA, 0);
    line(SCL, 0);
    return 1;
}
static int bit(unsigned value) {
    line(SDA, value);
    if (!clock_high()) return -1;
    int read = input(SDA);
    line(SCL, 0);
    return read;
}
static int send_byte(unsigned value) {
    for (unsigned mask = 128; mask; mask >>= 1)
        if (bit(value & mask) < 0) return 0;
    return bit(1) == 0;
}
static int gpio_transfer(uint8_t reg, uint8_t value, uint8_t *out, unsigned n) {
    int ok = 0;
    if (!start_bus() || !send_byte(address << 1)) goto done;
    bus |= 0x10;
    if (!send_byte(reg)) goto done;
    if (!n) { ok = send_byte(value); goto done; }
    if (!start_bus() || !send_byte((address << 1) | 1)) goto done;
    for (unsigned i = 0; i < n; ++i) {
        unsigned v = 0;
        for (unsigned j = 0; j < 8; ++j) {
            int b = bit(1);
            if (b < 0) goto done;
            v = (v << 1) | (unsigned)b;
        }
        out[i] = (uint8_t)v;
        if (bit(i+1 == n) < 0) goto done;
    }
    ok = 1;
done:
    stop_bus();
    return ok ? 0 : -M_EIO;
}

// One register write or subaddress + repeated START + burst read.
static int imu_transfer(uint8_t reg, uint8_t value, uint8_t *out, unsigned n) {
    if (bus & 0x80) return gpio_transfer(reg, value, out, n);
    tx[0] = reg;
    tx[1] = value;
    unsigned sent = n ? 1 : 2;
    TWIM(0x588) = address;
    TWIM(0x548) = sent;
    TWIM(0x538) = n;
    TWIM(0x200) = n ? (1u << 7) | (1u << 12) : (1u << 9);
    TWIM(0x500) = 6;
    TWIM(0x4c4) = TWIM(0x4c4); // ERRORSRC, write 1 to clear
    TWIM(0x124) = TWIM(0x104) = 0;
    __asm__ volatile("dmb" ::: "memory");
    TWIM(0x008) = 1;
    unsigned limit = 100000;
    while (!TWIM(0x104) && !TWIM(0x124) && --limit) {}
    unsigned errors = TWIM(0x4c4);
    if (!limit) errors |= 0x80;
    if (TWIM(0x54c) != sent) errors |= 0x40;
    if (n && TWIM(0x53c) != n) errors |= 0x20;
    int ok = !errors && !TWIM(0x124);
    if (!ok || stage == 2) status = errors;
    if (!TWIM(0x104)) {
        TWIM(0x014) = 1; // STOP after an error or a timeout
        limit = 100000;
        while (!TWIM(0x104) && --limit) {}
        ok = 0;
    }
    TWIM(0x500) = 0;
    __asm__ volatile("dmb" ::: "memory");
    if (!ok) return -M_EIO;
    for (unsigned i = 0; i < n; ++i) out[i] = rx[i];
    return 0;
}

// Bounded even when the timer is not advancing. Never reenter the VFS.
static int imu_wait(unsigned ms) {
    unsigned start = milliseconds();
    for (unsigned i = 0; i < 2000; ++i) {
        if (milliseconds() - start >= ms) return 0;
        usb_service();
        for (unsigned j = 0; j < 512; ++j) __asm__ volatile("nop");
    }
    return -M_EIO;
}
#else
// Tests/imu.c supplies a register model for native host builds.
void imu_power(int on);
int imu_transfer(uint8_t reg, uint8_t value, uint8_t *out, unsigned n);
int imu_wait(unsigned ms);
#endif

int imu_active(void) { return active; }

void imu_stop(void) {
    if (active) imu_power(0);
    active = 0;
}

int imu_start(void) {
    if (active) return 0;
    bus = identity = status = 0;
    stage = 1;
    address = 0x6a;
    imu_power(1);
    uint8_t v = 0;
    int result = -M_ENODEV;
    // Allow rail stabilization and sensor boot. Read the identity before
    // writing configuration. Probe only the two SA0 choices on this bus.
    for (unsigned i = 0; i < 6; ++i) {
        if (imu_wait(20)) goto fail;
        stage = 2;
        address = (i == 3 || i == 5) ? 0x6b : 0x6a;
#ifdef XIAO
        if (i == 0) bus = input(SDA) | input(SCL) << 1 | ((P1(0x510) >> POWER) & 1) << 2;
        if (i == 4) recover();
#endif
        if (imu_transfer(WHO, 0, &v, 1)) continue;
        identity = v;
        stage = 3;
        if (v == 0x6a || v == 0x69) break; // LSM6DS3TR-C or LSM6DS3
        if (v != 0 && v != 0xff) goto fail;
    }
    if (identity != 0x6a && identity != 0x69) goto fail;
    result = -M_EIO;
    // BDU and IF_INC. Both sensors at 104 Hz, +/-2 g and +/-250 dps.
    stage = 4;
    if (imu_transfer(CTRL3_C, 0x44, 0, 0)) goto fail;
    stage = 5;
    if (imu_transfer(CTRL1_XL, 0x40, 0, 0)) goto fail;
    stage = 6;
    if (imu_transfer(CTRL2_G, 0x40, 0, 0)) goto fail;
    stage = 7;
    // Allow the gyro to settle and require both data-ready flags.
    for (unsigned i = 0; i < 20; ++i) {
        if (imu_wait(5)) goto fail;
        if (i >= 7) {
            if (imu_transfer(STATUS, 0, &v, 1)) goto fail;
            status = v;
            if ((v & 3) == 3) { active = 1; stage = 8; return 0; }
        }
    }
fail:
    imu_power(0);
    return result;
}

static int scale(const uint8_t *p, int numerator, int denominator) {
    int raw = p[0] + ((int)p[1] << 8);
    if (raw >= 32768) raw -= 65536;
    int value = raw * numerator;
    return (value + (value < 0 ? -denominator : denominator) / 2) / denominator;
}

int imu_sample(int *values) {
    if (!values) return -M_EINVAL;
    if (!active) return -M_ENODEV;
    uint8_t raw[12];
    if (imu_transfer(OUTX_L_G, 0, raw, sizeof raw)) {
        stage = 9;
        imu_stop();
        return -M_EIO;
    }
    for (unsigned i = 0; i < 3; ++i) {
        values[i] = scale(raw + 6 + 2*i, 61, 1000); // 0.061 mg/LSB
        values[i + 3] = scale(raw + 2*i, 35, 4);    // 8.75 mdps/LSB
    }
    return 0;
}
#endif
