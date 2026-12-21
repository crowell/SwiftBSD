// Test opt-in semantics and exact VFS records without opening a real device.
#include "sensors.h"
#include "mabi.h"
#include "imu.h"
#include "mic.h"
#include <assert.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>

static int motion, audio, samples, fail;
static char out[128];
static unsigned count;
void uart_write(unsigned char c) {
    assert(count < sizeof out - 1);
    out[count++] = (char)c;
    out[count] = 0;
}

unsigned imu_info(unsigned index) { return index; }
int imu_active(void) { return motion; }
int imu_start(void) { motion = !fail; return fail ? -M_ENODEV : 0; }
void imu_stop(void) { motion = 0; }
int imu_sample(int *v) {
    assert(motion);
    ++samples;
    int data[] = { -490, 0, 870, -1000, 65000, -27001 };
    memcpy(v, data, sizeof data);
    return fail ? -M_EIO : 0;
}
int mic_active(void) { return audio; }
int mic_start(void) { audio = 1; return 0; }
void mic_stop(void) { audio = 0; }
int mic_sample(int *v) {
    assert(audio);
    ++samples;
    v[0] = 1000;
    for (unsigned i = 1; i < M_AUDIO_FIELDS; ++i) v[i] = fail ? INT_MIN : -96;
    return 0;
}

static void check(const char *cmd, const char *args, const char *expect) {
    count = 0;
    assert(sensor_command(cmd, args));
    assert(!strcmp(out, expect));
}

int main(void) {
    char text[112];
    struct m_snapshot s = {0};
    assert(!sensor_command("adc", "D0"));
    check("imu", "status", "imu: off\n");
    check("imu", "info", "imu: address 0x00 id 0x01 status 0x02 stage 0x03 bus 0x04\n");
    check("mic", "read", "mic: off\n");
    check("mic", "on anything", "usage: mic on|off|status|read\n");
    assert(sensor_line(SENSOR_IMU, text, sizeof text) == -M_ENODEV);
    assert(sensor_line(SENSOR_AUDIO, text, sizeof text) == -M_ENODEV);
    sensor_snapshot(&s);
    assert(!s.imu_ready && !s.audio_ready && !samples);
    check("imu", "on", "imu: on\n");
    check("imu", "read", "-490 0 870 -1000 65000 -27001\n");
    assert(!sensor_line(SENSOR_ACCEL, text, sizeof text) && !strcmp(text, "-490 0 870\n"));
    assert(!sensor_line(SENSOR_GYRO, text, sizeof text) && !strcmp(text, "-1000 65000 -27001\n"));
    sensor_snapshot(&s);
    assert(s.imu_ready && !s.audio_ready && s.imu[3] == -1000 && samples == 4);
    check("mic", "on", "mic: on\n");
    check("mic", "read",
          "1000 -96 -96 -96 -96 -96 -96 -96 -96 -96 -96 -96 -96 -96 -96 -96 -96 -96\n");
    sensor_snapshot(&s);
    assert(s.audio_ready && s.audio[0] == 1000 && s.audio[17] == -96 && samples == 7);
    fail = 1;
    assert(sensor_line(SENSOR_AUDIO, text, sizeof text) == -M_ENOSPC);
    assert(sensor_line(SENSOR_IMU, text, sizeof text) == -M_EIO);
    check("mic", "off", "mic: off\n");
    check("imu", "off", "imu: off\n");
#ifdef XIAO
    check("imu", "on", "imu: start failed\nimu: address 0x00 id 0x01 status 0x02 stage 0x03 bus 0x04\n");
#else
    check("imu", "on", "imu: unavailable in QEMU\n");
#endif
    sensor_snapshot(&s);
    assert(!s.imu_ready && !s.audio_ready && samples == 9);
    puts("SwiftBSD-M sensor opt-in, snapshots, formatted records and bounds passed");
}
