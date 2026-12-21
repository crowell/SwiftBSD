// Exercise host control requests and Ethernet framing without nRF registers.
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
    assert(total == 154 && data[4] == 4);
    assert(setup(0x80, 6, 0x200, 0, 64) == 64);
    assert(setup(0x80, 6, 0x200, 0, 65535) == (int)total);
    unsigned endpoints = 0, functions = 0, ethernet = 0, interfaces = 0;
    unsigned intf = 0, alt = 0, pending = 0;
    for (unsigned i = 0; i < total; i += data[i]) {
        const uint8_t *d = data + i;
        assert(d[0] >= 2 && i + d[0] <= total);
        if (d[1] == 11) {
            assert(d[0] == 8 && d[3] == 2 && d[4] == 2 && !d[6]);
            assert((d[2] == 0 && d[5] == 2) || (d[2] == 2 && d[5] == 6));
            functions |= 1 << d[2];
        } else if (d[1] == 4) {
            assert(d[0] == 9 && pending == 0);
            intf = d[2];
            alt = d[3];
            pending = d[4];
            assert(intf <= 3 && (alt == 0 || (intf == 3 && alt == 1)));
            assert(d[5] == (intf & 1 ? 10 : 2));
            interfaces |= 1 << (intf + alt);
        } else if (d[1] == 0x24 && intf == 2 && d[2] == 15) {
            assert(d[0] == 13 && d[3] == 3 && (d[8] | d[9] << 8) == 1514);
            ++ethernet;
        } else if (d[1] == 5) {
            assert(pending-- > 0 && d[0] == 7 && d[5] == 0);
            if (!(intf & 1)) {
                assert(d[3] == 3 && d[4] == 16 && d[2] == 0x82 + intf);
                endpoints |= intf ? CDC_IN4 : CDC_IN2;
            } else {
                assert(intf == 1 || alt == 1);
                assert(d[3] == 2 && d[4] == 64 && (d[2] & 127) == intf);
                if (intf == 1) endpoints |= d[2] == 1 ? CDC_OUT1 : CDC_IN1;
                else endpoints |= d[2] == 3 ? CDC_OUT3 : CDC_IN3;
            }
        }
    }
    assert(interfaces == 31 && functions == 5 && ethernet == 1 && pending == 0);
    assert(endpoints == (CDC_IN2 | CDC_OUT1 | CDC_IN1 | CDC_IN4 | CDC_OUT3 | CDC_IN3));
    assert(setup(0x80, 6, 0x300, 0, 255) == 4 && data[2] == 9 && data[3] == 4);
    for (unsigned i = 1; i <= 4; i++) {
        int n = setup(0x80, 6, 0x300 + i, 0x409, 255);
        assert(n > 2 && n == data[0] && data[1] == 3 && n % 2 == 0);
        for (int j = 3; j < n; j += 2) assert(!data[j]);
    }
    assert(setup(0x80, 6, 0x303, 0, 255) == 26);
    for (int i = 0; i < 12; ++i) assert(data[2 + i * 2] == "025342534401"[i]);
    assert(setup(0x80, 6, 0x305, 0, 255) == CDC_STALL);
    assert(setup(0x80, 6, 0x600, 0, 10) == CDC_STALL); // full speed only
}

static void ethernet(void) {
    uint8_t packet[16];
    const uint8_t host[6] = {2, 0x53, 0x42, 0x53, 0x44, 1};
    const uint8_t broadcast[6] = {255, 255, 255, 255, 255, 255};
    assert(setup(0x21, 0x43, 12, 2, 0) == CDC_STALL); // unconfigured
    assert(setup(0, 9, 1, 0, 0) == 0);
    assert(setup(0x21, 0x22, 1, 0, 0) == 0 && state.dtr);
    assert(setup(0x81, 10, 0, 3, 1) == 1 && !*data);
    assert(setup(0x81, 0, 0, 3, 2) == 2);
    assert(setup(0x82, 0, 0, 0x84, 2) == 2 && !*data);
    assert(setup(0x82, 0, 0, 0x83, 2) == CDC_STALL);
    assert(setup(0x21, 0x43, 12, 0, 0) == CDC_STALL);
    assert(setup(0x21, 0x43, 12, 2, 1) == CDC_STALL);
    assert(setup(0x21, 0x43, 32, 2, 0) == CDC_STALL);
    assert(setup(1, 11, 1, 2, 0) == CDC_STALL);
    assert(setup(1, 11, 2, 3, 0) == CDC_STALL);
    assert(setup(1, 11, 1, 3, 0) == 0 && state.network && state.dtr);
    assert(setup(0x81, 10, 0, 3, 1) == 1 && *data == 1);
    assert(ecm_accepts(&state, host) && ecm_accepts(&state, broadcast));
    assert(setup(0x21, 0x43, 4, 2, 0) == 0 && state.filter_set);
    assert(ecm_accepts(&state, host) && !ecm_accepts(&state, broadcast));
    assert(ecm_notify(&state, packet) == 8);
    assert(!memcmp(packet, "\xa1\0\1\0\2\0\0\0", 8));
    assert(ecm_notify(&state, packet) == 16);
    assert(!memcmp(packet, "\xa1\x2a\0\0\2\0\x08\0\0\x1b\xb7\0\0\x1b\xb7\0", 16));
    assert(ecm_notify(&state, packet) == 0);
    assert(setup(0x21, 0x43, 12, 2, 0) == 0);
    assert(ecm_accepts(&state, host) && ecm_accepts(&state, broadcast));
    assert(ecm_notify(&state, packet) == 16); // speed after resume
    assert(setup(2, 3, 0, 0x83, 0) == CDC_HALT);
    assert(setup(0x82, 0, 0, 0x83, 2) == 2 && *data);
    assert(setup(0x82, 0, 0, 3, 2) == 2 && !*data);
    assert(setup(1, 11, 0, 3, 0) == 0 && !state.halted && !state.network && state.dtr);
    assert(ecm_notify(&state, packet) == 8 && packet[2] == 0);
    assert(ecm_notify(&state, packet) == 0);
    assert(setup(1, 11, 1, 3, 0) == 0);
    assert(setup(0, 9, 0, 0, 0) == 0);
    assert(!state.network && !state.filter_set && !state.dtr && !ecm_notify(&state, packet));
}

static void framing(void) {
    struct ecm_frame tx = {0}, rx = {0};
    uint8_t packet[64];
    for (unsigned i = 0; i < ECM_FRAME; ++i) tx.data[i] = i;
    for (unsigned size = 14; size <= ECM_FRAME; ++size) {
        tx.size = size;
        unsigned packets = 0;
        while (tx.size) {
            unsigned n = ecm_transmit(&tx, packet);
            assert(n == (tx.size ? 64 : size % 64));
            assert(ecm_receive(&rx, packet, n) == (tx.size ? 0 : size));
            ++packets;
        }
        assert(packets == 1 + size / 64 && tx.sent == 0 && !rx.size);
        assert(!memcmp(tx.data, rx.data, size));
    }
    // Discard a malformed transfer all the way through its short packet.
    for (int i = 0; i < 30; ++i) assert(!ecm_receive(&rx, packet, 64));
    assert(!ecm_receive(&rx, packet, 18));
    assert(!ecm_receive(&rx, packet, 0));
    assert(!ecm_receive(&rx, packet, 13));
    assert(ecm_receive(&rx, packet, 42) == 42);
}

int main(void) {
    cdc_reset(&state);
    descriptors();
    ethernet();
    framing();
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
    puts("SwiftBSD-M USB ACM and ECM descriptors, requests, link notifications and framing passed");
}
