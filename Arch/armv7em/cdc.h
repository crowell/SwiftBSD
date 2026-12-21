// Full-speed CDC-ACM console and CDC-ECM Ethernet.
#pragma once
#include <stdint.h>

#define CDC_STALL    (-1)
#define CDC_LINE_OUT (-2)  // Commit the seven OUT bytes to line before status.
#define CDC_ADDRESS  (-3)  // nRF USBD handles SET_ADDRESS in hardware.
#define CDC_HALT     (-4)  // Apply halt to setup[4] before status.
#define CDC_CLEAR    (-5)  // Clear halt and reset the data toggle.

enum { CDC_OUT1 = 1, CDC_IN1 = 2, CDC_IN2 = 4, CDC_OUT3 = 8, CDC_IN3 = 16, CDC_IN4 = 32 };
enum { ECM_CONTROL = 2, ECM_DATA = 3, ECM_FRAME = 1514, ECM_PACKET = 64 };

struct cdc_state {
    uint8_t configured, dtr, line[7], halted, reply[2];
    uint8_t network, filter_set, filter, notify;
};

void cdc_reset(struct cdc_state *state);
// Positive length points to *reply until the next SETUP. Zero means status only.
int cdc_setup(struct cdc_state *state, const uint8_t setup[8], const uint8_t **reply);
// Return a queued ECM notification, or zero. Provide at least 16 bytes.
unsigned ecm_notify(struct cdc_state *state, uint8_t *packet);

struct ecm_frame {
    uint8_t data[ECM_FRAME];
    unsigned size, sent;
};

// Feed USB OUT packets, returning frame length on completion and zero otherwise.
unsigned ecm_receive(struct ecm_frame *frame, const uint8_t *packet, unsigned n);
// Set frame->size to begin a transfer. While nonzero, obtain the next IN packet.
// A zero-length packet terminates a transfer that exactly fills its last packet.
unsigned ecm_transmit(struct ecm_frame *frame, uint8_t *packet);
int ecm_accepts(const struct cdc_state *state, const uint8_t *dst);

// Bit 0 configured, bit 1 Ethernet data active, bit 2 packet filter set.
unsigned usb_network_state(void);
