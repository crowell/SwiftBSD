// Host-side protocol tests with a fake GATT stack.
#include "ble.h"
#include "s140.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static char log_buffer[128];
static unsigned used, state, error;
void uart_write(unsigned char byte) {
    assert(used + 1 < sizeof log_buffer);
    log_buffer[used++] = byte;
    log_buffer[used] = 0;
}

void usb_write(unsigned char byte) { uart_write(byte); }
void usb_flush(void) {}
unsigned s140_start(s140_trace_fn trace) {
    if (trace) trace("mock");
    state = S140_ADVERTISING;
    return 0;
}
unsigned s140_stop(void) { state = S140_OFF; return 0; }
unsigned s140_status(void) { return state; }
unsigned s140_poll(void) { return 0; }
unsigned s140_send(const unsigned char *bytes, unsigned len) {
    assert(state == S140_SUBSCRIBED && len == 4 && !memcmp(bytes, "pong", 4));
    return error;
}

static void check(const char *args, const char *expected) {
    used = 0;
    assert(ble_command("ble", args));
    assert(!strcmp(log_buffer, expected));
}

int main(void) {
    assert(!ble_command("ps", ""));
    check("status", "ble: off, queued 0, dropped 0\n");
    check("on", "ble: advertising, queued 0, dropped 0\n");
    check("send pong", "ble: no subscriber\n");
    state = S140_SUBSCRIBED;
    check("send 123456789012345678901", "ble: send 1..20 bytes\n");
    check("send pong", "ble: sent\n");
    error = 19;
    check("send pong", "ble: send error 19\n");
    const unsigned char data[] = { 'a', 0, 13, 27, 92, 255 };
    ble_receive(data, sizeof data);
    ble_receive((const unsigned char *)"reboot", 6);
    check("recv", "ble: a\\x00\\x0d\\x1b\\x5c\\xff\n");
    check("recv", "ble: reboot\n");
    check("recv", "ble: empty\n");
    for (unsigned i = 0; i < 9; ++i) ble_receive(data, sizeof data);
    check("", "ble: subscribed, queued 8, dropped 1\n");
    ble_receive(NULL, 0);
    check("recv", "ble: empty\n");
    ble_receive(data, sizeof data);
    check("off", "ble: off, queued 0, dropped 0\n");
    check("on trace", "ble step mock\r\nble: advertising, queued 0, dropped 0\n");
    puts("SwiftBSD-M BLE queue, disconnect, notification and input validation passed");
}
