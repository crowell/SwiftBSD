// Exercise host control requests without nRF register emulation.
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "cdc.h"

static struct cdc_state state;
static const uint8_t *data;

static int setup(unsigned type, unsigned request, unsigned value, unsigned index, unsigned length) {
    const uint8_t packet[] = {type, request, value, value >> 8, index, index >> 8,
                              length, length >> 8};
    return cdc_setup(&state, packet, &data);
}

static void descriptors(void) {
    assert(setup(0x80, 6, 0x100, 0, 8) == 8 && data[7] == 64);
    assert(setup(0, 5, 17, 0, 0) == CDC_ADDRESS);
    assert(setup(0x80, 6, 0x100, 0, 64) == 18);
    assert(data[0] == 18 && data[1] == 1 && data[17] == 1);
    assert(!memcmp(data + 8, "\x86\x28\x44\x80", 4));
    assert(setup(0x80, 6, 0x200, 0, 9) == 9);
    unsigned total = data[2] | data[3] << 8;
    assert(total == 75 && data[4] == 2);
    assert(setup(0x80, 6, 0x200, 0, 64) == 64);
    assert(setup(0x80, 6, 0x200, 0, 65535) == (int)total);
    unsigned endpoints = 0;
    for (unsigned i = 0; i < total; i += data[i]) {
        const uint8_t *d = data + i;
        assert(d[0] >= 2 && i + d[0] <= total);
        if (d[1] != 5) continue;
        assert(d[0] == 7 && d[5] == 0);
        if (d[2] == 0x82) {
            assert(d[3] == 3 && d[4] == 16);
            endpoints |= CDC_IN2;
        } else {
            assert(d[3] == 2 && d[4] == 64 && (d[2] == 1 || d[2] == 0x81));
            endpoints |= d[2] == 1 ? CDC_OUT1 : CDC_IN1;
        }
    }
    assert(endpoints == (CDC_IN2 | CDC_OUT1 | CDC_IN1));
    assert(setup(0x80, 6, 0x300, 0, 255) == 4 && data[2] == 9 && data[3] == 4);
    for (unsigned i = 1; i <= 2; i++) {
        int n = setup(0x80, 6, 0x300 + i, 0x409, 255);
        assert(n > 2 && n == data[0] && data[1] == 3 && n % 2 == 0);
        for (int j = 3; j < n; j += 2) assert(!data[j]);
    }
    assert(setup(0x80, 6, 0x303, 0, 255) == CDC_STALL);
    assert(setup(0x80, 6, 0x600, 0, 10) == CDC_STALL); // full speed only
}

int main(void) {
    cdc_reset(&state);
    descriptors();
    assert(setup(0x80, 8, 0, 0, 1) == 1 && !*data);
    assert(setup(0x21, 0x22, 1, 0, 0) == CDC_STALL);
    assert(setup(0, 9, 2, 0, 0) == CDC_STALL);
    assert(setup(0, 9, 1, 0, 0) == 0 && state.configured);
    assert(setup(0x81, 10, 0, 1, 1) == 1 && !*data);
    assert(setup(1, 11, 0, 1, 0) == 0);
    assert(setup(1, 11, 1, 1, 0) == CDC_STALL);

    assert(setup(0xa1, 0x21, 0, 0, 7) == 7);
    assert(!memcmp(data, "\x00\xc2\x01\x00\x00\x00\x08", 7));
    assert(setup(0x21, 0x20, 0, 0, 8) == CDC_STALL);
    assert(setup(0x21, 0x20, 0, 1, 7) == CDC_STALL);
    assert(setup(0x21, 0x20, 0, 0, 7) == CDC_LINE_OUT);
    memcpy(state.line, "\x80\x25\x00\x00\x00\x00\x08", 7);
    assert(setup(0xa1, 0x21, 0, 0, 7) == 7 && data[0] == 0x80 && data[1] == 0x25);
    assert(setup(0x21, 0x22, 3, 0, 0) == 0 && state.dtr);
    assert(setup(0x21, 0x22, 0, 0x100, 0) == CDC_STALL && state.dtr);
    assert(setup(0x21, 0x22, 2, 0, 0) == 0 && !state.dtr);

    assert(setup(2, 3, 0, 0x81, 0) == CDC_HALT);
    assert(setup(0x82, 0, 0, 0x81, 2) == 2 && *data == 1);
    assert(setup(0x82, 0, 0, 1, 2) == 2 && !*data);
    assert(setup(2, 1, 0, 0x81, 0) == CDC_CLEAR && !state.halted);
    assert(setup(2, 3, 0, 2, 0) == CDC_STALL);
    assert(setup(2, 3, 0, 0x82, 0) == CDC_HALT);
    assert(setup(0x21, 0x22, 1, 0, 0) == 0 && state.dtr);
    assert(setup(0, 9, 0, 0, 0) == 0);
    assert(!state.configured && !state.halted && !state.dtr);
    puts("SwiftBSD-M USB descriptors, CDC requests and endpoint status passed");
}
