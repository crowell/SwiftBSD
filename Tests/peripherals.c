// Host test of the same command parser and simulated pins used on MPS2.
#include "peripherals.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static char output[128];
static unsigned used;

void uart_write(unsigned char byte) {
    assert(used + 1 < sizeof(output));
    output[used++] = byte;
    output[used] = 0;
}

static void check(const char *cmd, const char *args, const char *expected) {
    used = 0;
    output[0] = 0;
    int handled = peripheral_command(cmd, args);
    assert(handled == (expected != NULL));
    if (!expected) expected = "";
    if (strcmp(output, expected)) {
        fprintf(stderr, "%s %s\nexpected %sgot %s", cmd, args, expected, output);
        assert(0);
    }
}

int main(void) {
    const char *emulated = "unavailable in QEMU\n";
    check("echo", "gpio", NULL);
    check("gpios", "mode D2 out", NULL);
    check("gpio", "read D2", "0\n");
    check("gpio", "write D2 1", "pin not output\n");
    check("gpio", "mode D2 out", "ok\n");
    check("gpio", "write D2 1", "ok\n");
    check("gpio", "read D2", "1\n");
    check("gpio", "read D10", "0\n");
    check("gpio", "write D2 0 extra", "usage: gpio write Dn 0|1\n");
    check("gpio", "mode D2 off extra", "usage: gpio mode Dn in|up|down|out|off\n");
    check("gpio", "read D2", "1\n");
    check("gpio", "mode D2 up", "ok\n");
    check("gpio", "read D2", "1\n");
    check("gpio", "mode D2 down", "ok\n");
    check("gpio", "read D2", "0\n");
    check("gpio", "mode D2 off", "ok\n");
    check("gpio", "read D6", "pin unavailable\n");
    check("gpio", "mode D7 out", "pin unavailable\n");
    check("gpio", "write D11 1", "pin unavailable\n");
    check("gpio", "mode D00 out", "pin unavailable\n");
    check("gpio", "read D", "pin unavailable\n");
    check("gpio", "read", "pin unavailable\n");
    check("gpio", "mode 0 out", "pin unavailable\n");
    check("gpio", "mode D0 out", "ok\n");
    check("adc", "D0", "pin busy\n");
    check("gpio", "mode D0 in", "ok\n");
    check("adc", "D0", emulated);
    check("adc", "D5", emulated);
    check("adc", "D8", "pin unavailable\n");
    check("adc", "D0 D1", "pin unavailable\n");
    check("i2c", "read 0x44 2", emulated);
    check("i2c", "reg 0x44 0xFF 16", emulated);
    check("i2c", "write 8 0", emulated);
    check("i2c", "write 0x77 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 255", emulated);
    check("i2c", "write 0x44 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17", "expected 1..16 bytes\n");
    check("i2c", "write 0x44 1 0x", "expected 1..16 bytes\n");
    check("i2c", "write 7 0", "invalid i2c address\n");
    check("i2c", "write 0x78 0", "invalid i2c address\n");
    check("i2c", "reg 0x44 -1 1", "usage: i2c reg addr byte count\n");
    check("i2c", "read 0x44 17", "expected count 1..16\n");
    check("i2c", "read 0x44 0", "expected count 1..16\n");
    check("i2c", "read 0x44 1 2", "expected count 1..16\n");
    check("gpio", "mode D4 out", "ok\n");
    check("i2c", "read 0x44 2", "pin busy\n");
    check("spi", "xfer D4 1", "pin busy\n");
    check("gpio", "mode D4 off", "ok\n");
    check("spi", "xfer D3 0x9F 0 0 0", emulated);
    check("spi", "  xfer\tD5 0Xab \t", emulated);
    check("spi", "xfer D6 1", "pin unavailable\n");
    check("spi", "xfer D8 1", "pin unavailable\n");
    check("spi", "xfer D1", "expected 1..16 bytes\n");
    check("spi", "xfer D1 1 256", "expected 1..16 bytes\n");
    check("spi", "xfer D1 4294967296", "expected 1..16 bytes\n");
    check("spi", "xfer D1 0x100", "expected 1..16 bytes\n");
    check("gpio", "mode D10 out", "ok\n");
    check("spi", "xfer D2 0x80", "pin busy\n");
    check("gpio", "mode D10 off", "ok\n");
    check("spi", "xfer D2 0x80", emulated);
    puts("SwiftBSD-M peripheral command tests passed");
}
