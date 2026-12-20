// One full-speed CDC-ACM function, with one control and one data interface.
#pragma once
#include <stdint.h>

#define CDC_STALL    (-1)
#define CDC_LINE_OUT (-2)  // Commit the seven OUT bytes to line before status.
#define CDC_ADDRESS  (-3)  // nRF USBD handles SET_ADDRESS in hardware.
#define CDC_HALT     (-4)  // Apply halt to setup[4] before status.
#define CDC_CLEAR    (-5)  // Clear halt and reset the data toggle.

enum { CDC_OUT1 = 1, CDC_IN1 = 2, CDC_IN2 = 4 };

struct cdc_state {
    uint8_t configured, dtr, line[7], halted, reply[2];
};

void cdc_reset(struct cdc_state *state);
// Positive length points to *reply until the next SETUP. Zero means status only.
int cdc_setup(struct cdc_state *state, const uint8_t setup[8], const uint8_t **reply);
