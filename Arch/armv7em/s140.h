// XIAO nRF52840 with S140 7.3.0. Call from a single thread with IRQs enabled.
#pragma once

enum { S140_OFF, S140_ADVERTISING, S140_CONNECTED, S140_SUBSCRIBED, S140_FAILED };

// The four operations return zero or a Nordic error code. One notification
// carries 1..20 bytes. Resource exhaustion means the caller should retry later.
typedef void (*s140_trace_fn)(const char *step);
unsigned s140_start(s140_trace_fn trace);
unsigned s140_stop(void);
unsigned s140_poll(void);
unsigned s140_send(const unsigned char *data, unsigned len);
unsigned s140_status(void);
const char *s140_interrupted(void);
unsigned s140_usb_power(void);

// Data is untrusted and valid only until return. (NULL, 0) signals disconnect.
void ble_receive(const unsigned char *data, unsigned len);
