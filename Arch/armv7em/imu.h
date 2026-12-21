// XIAO nRF52840 Sense motion sensor. All calls run on the console thread.
// Call imu_start explicitly to power the chip. No automatic boot probe.
#pragma once

int imu_start(void);
unsigned imu_info(unsigned index);
void imu_stop(void);
int imu_active(void);
// On success, write six signed values in chip coordinates: ax, ay, az (mg)
// and gx, gy, gz (millidegrees/s). On error leave the output untouched.
int imu_sample(int *values);
