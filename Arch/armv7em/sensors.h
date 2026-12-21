// Only the serial shell can switch on the sensors. Reading through the VFS
// or the web dashboard never starts either device.
#pragma once

enum sensor { SENSOR_IMU, SENSOR_ACCEL, SENSOR_GYRO, SENSOR_AUDIO };
int sensor_command(const char *cmd, const char *args);
int sensor_line(enum sensor node, char *text, unsigned capacity);
struct m_snapshot;
void sensor_snapshot(struct m_snapshot *s);
