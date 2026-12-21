// Register-level test double for the XIAO Sense LSM6DS3TR-C.
#include "imu.h"
#include "mabi.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static uint8_t regs[256];
static unsigned powered, elapsed, transfers, failed_reg, stopped_clock;

void imu_power(int on) {
    assert(powered != (unsigned)on);
    powered = on;
    if (on) {
        elapsed = transfers = 0;
        regs[0x10] = regs[0x11] = regs[0x12] = 0;
    }
}

int imu_wait(unsigned ms) {
    assert(powered);
    elapsed += ms;
    assert(elapsed <= 220);
    return stopped_clock ? -M_EIO : 0;
}

int imu_transfer(uint8_t reg, uint8_t value, uint8_t *out, unsigned n) {
    assert(powered && elapsed >= 20);
    ++transfers;
    if (reg == failed_reg) return -M_EIO;
    if (!n) {
        assert(!out && reg >= 0x10 && reg <= 0x12);
        regs[reg] = value;
    } else {
        if (reg == 0x22) assert(n == 12 && elapsed >= 35);
        else assert(n == 1 && (reg == 0x0f || reg == 0x1e));
        memcpy(out, regs + reg, n);
    }
    return 0;
}

int main(void) {
    int values[6] = {42};
    assert(!imu_active() && !powered);
    assert(imu_sample(values) == -M_ENODEV && values[0] == 42);
    assert(imu_start() == -M_ENODEV && !powered && transfers == 6);
    assert(imu_info(0) == 0x6b && imu_info(1) == 0);
    regs[0x0f] = 0x55;
    assert(imu_start() == -M_ENODEV && !powered && transfers == 1);
    assert(imu_info(1) == 0x55 && imu_info(3) == 3);
    regs[0x0f] = 0x6a;
    stopped_clock = 1;
    assert(imu_start() < 0 && !powered && transfers == 0);
    stopped_clock = 0;
    regs[0x1e] = 1; // Only the accelerometer is ready.
    assert(imu_start() == -M_EIO && !powered && !imu_active());
    regs[0x1e] = 3;
    for (failed_reg = 0x0f; failed_reg <= 0x12; ++failed_reg)
        assert(imu_start() < 0 && !powered && !imu_active());
    failed_reg = 0;
    assert(!imu_start() && powered && imu_active());
    assert(regs[0x10] == 0x40 && regs[0x11] == 0x40 && regs[0x12] == 0x44);
    unsigned before = transfers;
    assert(!imu_start() && transfers == before);
    assert(imu_sample(NULL) == -M_EINVAL);
    // Chip order is gyro, then accelerometer. Test signed little-endian
    // extremes and rounded conversion at +/-1 g and fractional mdps.
    uint8_t raw[] = { 0,128, 255,127, 254,255, 0,64, 0,192, 0,0 };
    memcpy(regs + 0x22, raw, 12);
    for (int i = 0; i < 2; ++i) {
        assert(!imu_sample(values));
        assert(values[0] == 999 && values[1] == -999 && values[2] == 0);
        assert(values[3] == -286720 && values[4] == 286711 && values[5] == -18);
    }
    failed_reg = 0x22;
    assert(imu_sample(values) == -M_EIO && values[5] == -18);
    assert(!imu_active() && !powered);
    failed_reg = 0;
    regs[0x0f] = 0x69;
    assert(!imu_start() && imu_info(1) == 0x69 && imu_info(3) == 8);
    imu_stop();
    imu_stop();
    assert(!powered && !imu_active());
    puts("SwiftBSD-M Sense IMU identity, timing, scaling, faults and shutdown passed");
}
