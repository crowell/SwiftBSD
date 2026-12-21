// One synchronous sample per open, cat, read command or dashboard refresh.
#include "sensors.h"
#include "mabi.h"
#include "platform.h"
#include "imu.h"
#include "mic.h"

static int sample(int audio, int *values) {
    if (!(audio ? mic_active() : imu_active())) return -M_ENODEV;
    if (audio ? mic_sample(values) : imu_sample(values)) return -M_EIO;
    return 0;
}

void sensor_snapshot(struct m_snapshot *s) {
    s->imu_ready = sample(0, s->imu) == 0;
    s->audio_ready = sample(1, s->audio) == 0;
}

// Fields are integer mg and millidegrees/s for motion, or peak Hz followed
// by a dBFS level and sixteen spectral bins. No PCM leaves the driver.
int sensor_line(enum sensor node, char *text, unsigned capacity) {
    int values[M_AUDIO_FIELDS];
    int rc = sample(node == SENSOR_AUDIO, values);
    if (rc) return rc;
    unsigned start = node == SENSOR_GYRO ? 3 : 0;
    unsigned stop = node == SENSOR_AUDIO ? M_AUDIO_FIELDS :
                    node == SENSOR_ACCEL ? 3 : M_IMU_FIELDS;
    unsigned pos = 0;
    for (unsigned i = start; i < stop; ++i) {
        int n = values[i];
        unsigned magnitude = n < 0 ? 0u - (unsigned)n : (unsigned)n;
        char digits[10];
        unsigned len = 0;
        do {
            digits[len++] = '0' + magnitude % 10;
            magnitude /= 10;
        } while (magnitude);
        if (pos + (n < 0) + len + 2 > capacity) return -M_ENOSPC;
        if (n < 0) text[pos++] = '-';
        while (len) text[pos++] = digits[--len];
        text[pos++] = (i + 1 == stop) ? '\n' : ' ';
    }
    text[pos] = 0;
    return 0;
}

static int equal(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return *a == *b;
}

static void put(const char *p) { while (*p) uart_write(*p++); }

static void imu_report(void) {
    static const char *const labels[] = { "imu: address ", " id ", " status ", " stage ", " bus " };
    static const char hex[] = "0123456789abcdef";
    for (unsigned i = 0; i < 5; ++i) {
        unsigned v = imu_info(i);
        put(labels[i]);
        put("0x");
        uart_write(hex[(v >> 4) & 15]);
        uart_write(hex[v & 15]);
    }
    uart_write('\n');
}

int sensor_command(const char *cmd, const char *args) {
    int audio = equal(cmd, "mic");
    if (!audio && !equal(cmd, "imu")) return 0;
    if (!audio && equal(args, "info")) { imu_report(); return 1; }
    if (equal(args, "read")) {
        char line[112];
        int rc = sensor_line(audio ? SENSOR_AUDIO : SENSOR_IMU, line, sizeof line);
        if (!rc) put(line);
        else {
            put(cmd);
            put(rc == -M_ENODEV ? ": off\n" : ": read failed\n");
        }
        return 1;
    }
    if (equal(args, "on")) {
        if (audio ? mic_start() : imu_start()) {
            put(cmd);
#ifdef XIAO
            put(": start failed\n");
            if (!audio) imu_report();
#else
            put(": unavailable in QEMU\n");
#endif
            return 1;
        }
    } else if (equal(args, "off")) {
        if (audio) mic_stop();
        else imu_stop();
    } else if (*args && !equal(args, "status")) {
        put("usage: "); put(cmd); put(" on|off|status|read\n");
        return 1;
    }
    put(cmd);
    put((audio ? mic_active() : imu_active()) ? ": on\n" : ": off\n");
    return 1;
}
