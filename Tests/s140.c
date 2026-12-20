// Run the XIAO driver on MPS2 with a minimal SVC handler instead of the radio
// firmware. Check register arguments and byte offsets independently of the
// driver's C structures. No Bluetooth protocol or radio timing is emulated.
#include "s140.h"
#include <stdint.h>

#define WORD(a) (*(volatile uint32_t *)(a))
#define HALF(a) (*(volatile uint16_t *)(a))
#define BYTE(a) (*(volatile uint8_t *)(a))
#define VTOR WORD(0xe000ed08u)
#define MBR_ROUTE WORD(0x20000000u)
#define HFCLKSTART WORD(0x20001000u)
#define HFCLKSTAT WORD(0x2000140cu)
#define USBREGSTATUS WORD(0x20001438u)
#define LFCLKSTAT WORD(0x20001418u)

static void semihost(unsigned op, uintptr_t data) {
    register unsigned r0 __asm__("r0") = op;
    register unsigned r1 __asm__("r1") = data;
    __asm__ volatile("bkpt #0xab" : "+r"(r0), "+r"(r1) : : "memory", "cc");
}

static _Noreturn void finish(const char *message, unsigned code) {
    unsigned args[2] = { 0x20026, code };
    semihost(4, (uintptr_t)message);
    semihost(0x20, (uintptr_t)args);
    for (;;) {}
}

#define CHECK(x) do { if (!(x)) finish("S140 check failed: " #x "\n", 1); } while (0)

enum { LINK = 17, RX = 4, TX = 8, CCCD = 9 };
static volatile unsigned forwarded, steps;
static void trace(const char *s) { CHECK(*s); ++steps; }
static volatile unsigned enabled, clock_requested, advertised, bytes, cleared;
static volatile unsigned pending, reply, write_handle, subscription, truncated;
static volatile unsigned config_error, tx_error;

void ble_receive(const unsigned char *p, unsigned n) {
    if (!p && !n) { ++cleared; return; }
    CHECK(n == 3 && p[0] == 'a' && p[1] == 'b' && p[2] == 'c');
    bytes += n;
}

static unsigned next_event(unsigned buffer, unsigned size) {
    CHECK(HALF(size) >= 38 && !(buffer & 3));
    if (!pending) return 5; // NRF_ERROR_NOT_FOUND
    HALF(buffer) = pending;
    HALF(buffer + 4) = LINK;
    unsigned length = 32;
    if (pending == 0x50) {
        HALF(buffer + 6) = write_handle;
        BYTE(buffer + 12) = 1; // Write with response.
        HALF(buffer + 14) = 0;
        unsigned n = write_handle == CCCD ? 2 : 3;
        HALF(buffer + 16) = n;
        BYTE(buffer + 18) = n == 2 ? subscription : 'a';
        BYTE(buffer + 19) = n == 2 ? 0 : 'b';
        BYTE(buffer + 20) = 'c';
        length = truncated ? 18 : 18 + n;
    }
    HALF(buffer + 2) = HALF(size) = length;
    pending = 0;
    return 0;
}

static unsigned call(unsigned op, unsigned a, unsigned b, unsigned c, unsigned d) {
    CHECK(VTOR == 0);
    CHECK(op == 0x10 || op == 0x12 || op == 0x13 || enabled);
    if (op != 0x4b && op != 0x61) reply = op;
    switch (op) {
    case 0x12: BYTE(a) = enabled; return 0;
    case 0x13: CHECK(a == 0x27000); forwarded = a; return 0;
    case 0x10:
        CHECK(a && b && !enabled && forwarded == 0x27000);
        CHECK(BYTE(a) == (LFCLKSTAT & 3));
        if (BYTE(a)) CHECK(!BYTE(a + 1) && !BYTE(a + 2) && !BYTE(a + 3));
        else CHECK(BYTE(a + 1) == 16 && BYTE(a + 2) == 2 && BYTE(a + 3) == 1);
        CHECK(s140_interrupted());
        enabled = 1;
        return 0;
    case 0x11:
        enabled = clock_requested = 0;
        return 0;
    case 0x42: clock_requested = 1; return 0;
    case 0x44:
        CHECK(clock_requested);
        WORD(a) = ++clock_requested >= 3;
        return 0;
    case 0x4b: return 5; // SoC event queue empty.
    case 0x50: WORD(a) = 3; return 0;
    case 0x60: CHECK(clock_requested >= 3 && WORD(a) == 0x20008000); return 0;
    case 0x61: return next_event(a, b);
    case 0x62:
        CHECK(BYTE(a) == 0x9e && BYTE(a + 15) == 0x6e && !BYTE(a + 12));
        BYTE(b) = 2;
        return 0;
    case 0x66: CHECK(a == LINK && !b); return 0;
    case 0x72: // Advertising and scan response buffers, then legacy GAP params.
        CHECK(BYTE(a) == 255 && HALF(b + 4) == 21 && HALF(b + 12) == 12);
        CHECK(BYTE(WORD(b) + 17) == 1 && BYTE(WORD(b + 8) + 2) == 'S');
        CHECK(BYTE(c) == 1 && WORD(c + 8) == 160 && !BYTE(c + 20));
        CHECK(BYTE(c + 21) == 1 && BYTE(c + 22) == 1);
        BYTE(a) = 19;
        return 0;
    case 0x73: CHECK(a == 19 && !b); ++advertised; return 0;
    case 0x75: CHECK(a == LINK && !b); return 0;
    case 0x76: CHECK(a == LINK && b == 0x13); return 0;
    case 0x7c: CHECK(!BYTE(a) && c == 10 && BYTE(b) == 'S' && BYTE(b + 9) == 'M'); return 0;
    case 0x7f: CHECK(a == LINK && b == 0x85 && !c && !d); return 0;
    case 0x86: CHECK(a == LINK && !b && !c && !d); return 0;
    case 0x8f: CHECK(a == LINK && !BYTE(b) && !BYTE(b + 1)); return 0;
    case 0x90: CHECK(a == LINK && !b && !c); return 0;
    case 0xa8:
        CHECK(a == 1 && HALF(b) == 1 && BYTE(b + 2) == 2);
        HALF(c) = 2;
        return 0;
    case 0xaa: // Characteristic metadata, value permissions and output handles.
        CHECK(a == 2 && BYTE(WORD(c) + 2) == 2 && HALF(c + 12) == 20);
        CHECK(BYTE(WORD(c + 4) + 2) == 3 && !BYTE(WORD(c + 4)));
        if (config_error) return config_error;
        if (HALF(WORD(c)) == 2) {
            CHECK(BYTE(b) == 12 && BYTE(WORD(c + 4) + 1) == 0x11 && !WORD(b + 20));
            HALF(d) = RX;
        } else {
            CHECK(HALF(WORD(c)) == 3 && BYTE(b) == 16 && !BYTE(WORD(c + 4) + 1));
            CHECK(BYTE(WORD(b + 20)) == 0x11 && BYTE(WORD(b + 20) + 1) == 0x11);
            HALF(d) = TX;
            HALF(d + 4) = CCCD;
        }
        return 0;
    case 0xae:
        CHECK(a == LINK && HALF(b) == TX && BYTE(b + 2) == 1);
        CHECK(HALF(WORD(b + 8)) == 1 && BYTE(WORD(b + 12)) == 'x');
        return tx_error;
    case 0xb1: CHECK(a == LINK && !b && !c && !d); return 0;
    case 0xb5: CHECK(a == LINK && b == 23); return 0;
    default: finish("Unexpected S140 SVC\n", 1);
    }
}

void svc_dispatch(unsigned *frame) {
    unsigned op = BYTE(frame[6] - 2); // Thumb SVC immediate before saved PC.
    frame[0] = call(op, frame[0], frame[1], frame[2], frame[3]);
}

__attribute__((naked)) static void svc(void) {
    __asm__ volatile("mrs r0, psp\nb svc_dispatch");
}

static void fault(void) { finish("S140 test fault\n", 1); }

static void deliver(unsigned id, unsigned expected_reply) {
    pending = id;
    reply = 0;
    CHECK(!s140_poll() && !pending && reply == expected_reply);
}

__attribute__((used, section(".metadata")))
static volatile unsigned metadata[6] = { [2] = 0x27000, [4] = 140 };

void test(void) {
    VTOR = 0x27000;
    USBREGSTATUS = 1;
    HFCLKSTAT = 0x10001;
    CHECK(s140_status() == S140_OFF && s140_usb_power() == 1);
    CHECK(s140_start(0) == 6 && !enabled && VTOR == 0x27000); // Unknown firmware.
    metadata[5] = 7003000;
    CHECK(s140_start(0) == 8 && !enabled && VTOR == 0x27000); // Missing MBR route.
    MBR_ROUTE = 0x1000;
    CHECK(s140_start(0) == 13 && !enabled && VTOR == 0x27000);
    LFCLKSTAT = 0x10001;
    CHECK(!s140_start(trace) && s140_status() == S140_ADVERTISING && advertised == 1);
    CHECK(steps == 8 && !s140_interrupted());
    CHECK(s140_usb_power() == 3 && s140_start(0) == 8);
    const unsigned char x[] = "x";
    deliver(0x10, 0xb1);
    CHECK(s140_status() == S140_CONNECTED && s140_send(x, 1) == 8);
    deliver(0x55, 0xb5); // MTU
    deliver(0x13, 0x7f); // pairing rejected
    deliver(0x14, 0x86); // no stored keys
    deliver(0x01, 0x66); // no queued writes
    deliver(0x21, 0x8f); // PHY
    deliver(0x23, 0x90); // data length
    write_handle = RX;
    deliver(0x50, 0);
    truncated = 1;
    deliver(0x50, 0);
    CHECK(bytes == 3);
    truncated = 0;
    write_handle = CCCD;
    subscription = 1;
    deliver(0x50, 0);
    CHECK(s140_status() == S140_SUBSCRIBED && s140_send(x, 21) == 9);
    tx_error = 19; // NRF_ERROR_RESOURCES
    CHECK(s140_send(x, 1) == 19);
    tx_error = 0;
    CHECK(!s140_send(x, 1));
    subscription = 0;
    deliver(0x50, 0);
    CHECK(s140_status() == S140_CONNECTED);
    deliver(0x11, 0x73);
    CHECK(s140_status() == S140_ADVERTISING && advertised == 2 && cleared == 1);
    CHECK(!s140_stop() && s140_status() == S140_OFF && HFCLKSTART == 1);
    CHECK(VTOR == 0x27000 && !enabled && s140_usb_power() == 1);
    LFCLKSTAT = 0x10000;
    config_error = 4;
    CHECK(s140_start(0) == 4 && s140_status() == S140_FAILED);
    CHECK(VTOR == 0x27000 && !enabled && !s140_stop());
    finish("SwiftBSD-M S140 mock SVC and Nordic UART tests passed\n", 0);
}

__attribute__((naked)) void reset(void) {
    __asm__ volatile("ldr r0, =0x20038000\nmsr psp, r0\nmovs r0, #2\n"
                     "msr control, r0\nisb\nb test");
}

__attribute__((used, section(".vectors")))
static const void *const vectors[16] = {
    [0] = (void *)0x20040000, [1] = reset, [2 ... 10] = fault, [11] = svc, [12 ... 15] = fault
};
__attribute__((used, section(".application")))
static const void *const app[16] = { [0] = (void *)0x20040000, [1] = reset, [2 ... 15] = fault };
