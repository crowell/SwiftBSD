// SwiftBSD-M external header pins. No pin or bus is touched at boot.
#include "peripherals.h"
#include "platform.h"
#include <stdint.h>

enum { MAX_BYTES = 16, INVALID = 255, PIN_COUNT = 11 };

// Values are GPIO PIN_CNF encodings. Leave the input buffer connected
// on GPIO outputs so read samples the pad, even while driving it.
enum { INPUT = 0, OUTPUT = 1, OFF = 2, DOWN = 4, UP = 12 };
static uint8_t modes[PIN_COUNT] = { OFF, OFF, OFF, OFF, OFF, OFF,
                                    OFF, OFF, OFF, OFF, OFF };

static void line(const char *s) {
    while (*s) uart_write(*s++);
    uart_write('\n');
}

static void spaces(const char **s) {
    while (**s == ' ' || **s == '\t') ++*s;
}

static int same(const char *s, const char *word) {
    while (*word && *s == *word) { s++; word++; }
    return *s == *word;
}

static int take(const char **s, const char *word) {
    const char *p = *s;
    while (*word && *p == *word) { p++; word++; }
    if (*word || (*p && *p != ' ' && *p != '\t')) return 0;
    *s = p;
    spaces(s);
    return 1;
}

// Read one unsigned decimal or hexadecimal byte. Reject partially valid
// tokens and check the bound after each digit, including on very long input.
static int number(const char **s) {
    const char *p = *s;
    int base = 10;
    if (p[0] == '0' && (p[1] == 'x' || p[1] == 'X')) {
        p += 2;
        base = 16;
    }
    const char *digits = p;
    int n = 0;
    for (; *p && *p != ' ' && *p != '\t'; p++) {
        int digit;
        if (*p >= '0' && *p <= '9') digit = *p - '0';
        else if (*p >= 'a' && *p <= 'f') digit = *p - 'a' + 10;
        else if (*p >= 'A' && *p <= 'F') digit = *p - 'A' + 10;
        else return -1;
        if (digit >= base) return -1;
        n = base * n + digit;
        if (n > 255) return -1;
    }
    if (p == digits) return -1;
    *s = p;
    spaces(s);
    return n;
}

static unsigned pin_number(const char **s) {
    const char *p = *s;
    if (*p++ != 'D' || *p < '0' || *p > '9') return INVALID;
    unsigned pin = *p++ - '0';
    if (pin == 1 && *p == '0') { pin = 10; p++; }
    // D6 and D7 belong to the UART. Never expose arbitrary SoC pads.
    if (pin == 6 || pin == 7 || (*p && *p != ' ' && *p != '\t')) return INVALID;
    *s = p;
    spaces(s);
    return pin;
}

#ifdef XIAO
#define REG(address) (*(volatile uint32_t *)(address))
#define TWIM(offset) REG(0x40003000u + (offset))
#define SPI(offset) REG(0x40023000u + (offset))
#define ADC(offset) REG(0x40007000u + (offset))

// XIAO nRF52840 and Sense, encoded as 32 * port + pad for PSEL.
static const uint8_t pads[PIN_COUNT] = { 2, 3, 28, 29, 4, 5, INVALID, INVALID, 45, 46, 47 };

static unsigned port(unsigned pin) {
    return pads[pin] >= 32 ? 0x50000300u : 0x50000000u;
}

static void configure(unsigned pin, unsigned cnf) {
    REG(port(pin) + 0x700 + 4 * (pads[pin] & 31)) = cnf;
}

static void drive(unsigned pin, unsigned high) {
    REG(port(pin) + (high ? 0x508 : 0x50c)) = 1u << (pads[pin] & 31);
}

static int sample(unsigned pin) {
    return (REG(port(pin) + 0x510) >> (pads[pin] & 31)) & 1;
}

// Bound waits even if the device, bus or timer stops responding.
static int wait_event(volatile uint32_t *event) {
    for (unsigned i = 0; i < 100000; i++) if (*event) return 1;
    return 0;
}

// EasyDMA must always point into RAM. Use permanent buffers so that even
// a failed STOP cannot leave the peripheral pointing into a dead stack frame.
_Alignas(4) static uint8_t tx[MAX_BYTES], rx[MAX_BYTES];
_Alignas(4) static int16_t conversion;

static const char *i2c_transfer(unsigned address, unsigned sent, unsigned received) {
    TWIM(0x500) = 0;               // TWIM0
    TWIM(0x308) = ~0u;             // INTENCLR
    configure(4, (6 << 8) | UP);   // S0D1, open drain
    configure(5, (6 << 8) | UP);
    TWIM(0x508) = pads[5];         // SCL
    TWIM(0x50c) = pads[4];         // SDA
    TWIM(0x524) = 0x01980000;      // 100 kHz
    TWIM(0x588) = address;
    TWIM(0x534) = (uintptr_t)rx;
    TWIM(0x538) = received;
    TWIM(0x540) = 0;               // RXD.LIST
    TWIM(0x544) = (uintptr_t)tx;
    TWIM(0x548) = sent;
    TWIM(0x550) = 0;               // TXD.LIST
    TWIM(0x200) = received ? ((sent ? 1u << 7 : 0) | (1u << 12)) : 1u << 9;
    // LASTTX -> STARTRX for a repeated start, last byte -> STOP.
    TWIM(0x500) = 6;
    TWIM(0x4c4) = TWIM(0x4c4);     // ERRORSRC, write 1 to clear
    TWIM(0x124) = 0;               // ERROR
    TWIM(0x104) = 0;               // STOPPED
    __asm__ volatile("dmb" ::: "memory");
    TWIM(sent ? 0x008 : 0x000) = 1; // STARTTX or STARTRX
    unsigned limit = 200000;
    while (!TWIM(0x104) && !TWIM(0x124) && --limit) {}
    if (!TWIM(0x104)) {
        TWIM(0x014) = 1;           // STOP, also needed after NACK
        if (!wait_event(&TWIM(0x104))) limit = 0;
    }
    unsigned error = TWIM(0x4c4);
    int failed = TWIM(0x124) || error || (sent && TWIM(0x54c) != sent)
                 || (received && TWIM(0x53c) != received);
    TWIM(0x500) = 0;
    __asm__ volatile("dmb" ::: "memory");
    configure(4, modes[4]);
    configure(5, modes[5]);
    if (!limit) return "i2c timeout";
    if (error & 6) return "i2c nack";
    return failed ? "i2c error" : 0;
}

static const char *spi_transfer(unsigned cs, unsigned count) {
    SPI(0x500) = 0;                // SPI2, legacy byte mode
    SPI(0x308) = ~0u;
    drive(cs, 1);
    configure(cs, OUTPUT);
    drive(8, 0);
    drive(10, 0);
    configure(8, OUTPUT);
    configure(9, INPUT);
    configure(10, OUTPUT);
    SPI(0x508) = pads[8];          // SCK
    SPI(0x50c) = pads[10];         // MOSI
    SPI(0x510) = pads[9];          // MISO
    SPI(0x524) = 0x10000000;       // 1 MHz
    SPI(0x554) = 0;                // Mode 0, MSB first
    SPI(0x500) = 1;
    drive(cs, 0);
    unsigned i;
    for (i = 0; i < count; i++) {
        SPI(0x108) = 0;            // READY
        SPI(0x51c) = tx[i];
        if (!wait_event(&SPI(0x108))) break;
        rx[i] = SPI(0x518);
    }
    drive(cs, 1);
    SPI(0x500) = 0;
    for (unsigned j = 8; j <= 10; j++) configure(j, modes[j]);
    configure(cs, modes[cs]);
    return i == count ? 0 : "spi timeout";
}

int adc_sample(unsigned pin) {
    if (pin > 5 || modes[pin] == OUTPUT) return -1;
    static const uint8_t positive[] = { 1, 2, 5, 6, 3, 4 }; // AIN0..7 encoded 1..8
    ADC(0x500) = 0;
    ADC(0x308) = ~0u;
    configure(pin, OFF);           // Disconnect the digital input buffer.
    for (unsigned i = 1; i < 8; i++) ADC(0x510 + 16 * i) = 0;
    ADC(0x510) = positive[pin];
    ADC(0x514) = 0;               // Single-ended
    ADC(0x518) = 5u << 16;        // 30 us, internal 0.6 V reference, gain 1/6
    ADC(0x5f0) = 2;               // 12 bits
    ADC(0x5f4) = 0;               // No oversampling
    ADC(0x5f8) = 0;               // SAMPLE task
    ADC(0x62c) = (uintptr_t)&conversion;
    ADC(0x630) = 1;
    ADC(0x500) = 1;
    ADC(0x100) = 0;               // STARTED
    ADC(0x104) = 0;               // END
    ADC(0x114) = 0;               // STOPPED
    __asm__ volatile("dmb" ::: "memory");
    ADC(0x000) = 1;               // START
    int done = wait_event(&ADC(0x100));
    if (done) {
        ADC(0x004) = 1;           // SAMPLE
        done = wait_event(&ADC(0x104));
    }
    ADC(0x008) = 1;               // STOP
    done = wait_event(&ADC(0x114)) && done && ADC(0x634) == 1;
    ADC(0x500) = 0;
    __asm__ volatile("dmb" ::: "memory");
    configure(pin, modes[pin]);
    if (!done) return -1;
    return conversion < 0 ? 0 : conversion > 4095 ? 4095 : conversion;
}

static void adc_read(unsigned pin) {
    int sample = adc_sample(pin);
    if (sample < 0) { line("adc error"); return; }
    unsigned value = (unsigned)sample;
    unsigned divisor = 1000;
    while (divisor > 1 && value < divisor) divisor /= 10;
    for (; divisor; divisor /= 10) uart_write('0' + (value / divisor) % 10);
    uart_write('\n');
}
#else
// MPS2 tests exercise GPIO state and argument validation only.
int adc_sample(unsigned pin) { (void)pin; return -1; }
static uint8_t latch[PIN_COUNT], tx[MAX_BYTES];
static void configure(unsigned pin, unsigned mode) { (void)pin; (void)mode; }
static void drive(unsigned pin, unsigned high) { latch[pin] = high; }
static int sample(unsigned pin) {
    return modes[pin] == OUTPUT ? latch[pin] : modes[pin] == UP;
}
#endif

static void gpio(const char *s) {
    int set = take(&s, "mode"), write = !set && take(&s, "write");
    if (!set && !write && !take(&s, "read")) {
        line("usage: gpio mode|read|write Dn ...");
        return;
    }
    unsigned pin = pin_number(&s);
    if (pin == INVALID) { line("pin unavailable"); return; }
    if (set) {
        unsigned mode = take(&s, "out") ? OUTPUT : take(&s, "in") ? INPUT :
                        take(&s, "up") ? UP : take(&s, "down") ? DOWN :
                        take(&s, "off") ? OFF : INVALID;
        if (mode == INVALID || *s) { line("usage: gpio mode Dn in|up|down|out|off"); return; }
        if (mode == OUTPUT) drive(pin, 0);
        modes[pin] = mode;
        configure(pin, mode);
    } else if (write) {
        int value = number(&s);
        if (value < 0 || value > 1 || *s) { line("usage: gpio write Dn 0|1"); return; }
        if (modes[pin] != OUTPUT) { line("pin not output"); return; }
        drive(pin, value);
    } else {
        if (*s) { line("usage: gpio read Dn"); return; }
        if (modes[pin] == OFF) configure(pin, INPUT);
        int high = sample(pin);
        if (modes[pin] == OFF) configure(pin, OFF);
        line(high ? "1" : "0");
        return;
    }
    line("ok");
}

static int read_bytes(const char *s) {
    int count = 0;
    while (*s && count < MAX_BYTES) {
        int byte = number(&s);
        if (byte < 0) return 0;
        tx[count++] = byte;
    }
    return *s ? 0 : count;
}

#ifdef XIAO
static void result(const char *error, unsigned count) {
    static const char hex[] = "0123456789abcdef";
    if (error || !count) { line(error ? error : "ok"); return; }
    for (unsigned i = 0; i < count; i++) {
        if (i) uart_write(' ');
        uart_write(hex[rx[i] >> 4]);
        uart_write(hex[rx[i] & 15]);
    }
    uart_write('\n');
}
#endif

static void i2c(const char *s) {
    int reg = take(&s, "reg");
    int write = !reg && take(&s, "write");
    if (!reg && !write && !take(&s, "read")) {
        line("usage: i2c read|write|reg addr ...");
        return;
    }
    int address = number(&s);
    if (address < 8 || address > 0x77) { line("invalid i2c address"); return; }
    int sent = 0, received = 0;
    if (write) {
        sent = read_bytes(s);
        if (!sent) { line("expected 1..16 bytes"); return; }
    } else {
        if (reg) {
            int byte = number(&s);
            if (byte < 0) { line("usage: i2c reg addr byte count"); return; }
            tx[sent++] = byte;
        }
        received = number(&s);
        if (received < 1 || received > MAX_BYTES || *s) { line("expected count 1..16"); return; }
    }
    if (modes[4] == OUTPUT || modes[5] == OUTPUT) { line("pin busy"); return; }
#ifdef XIAO
    result(i2c_transfer(address, sent, received), received);
#else
    line("unavailable in QEMU");
#endif
}

static void spi(const char *s) {
    if (!take(&s, "xfer")) { line("usage: spi xfer Dn byte ..."); return; }
    unsigned cs = pin_number(&s);
    if (cs > 5) { line("pin unavailable"); return; }
    int count = read_bytes(s);
    if (!count) { line("expected 1..16 bytes"); return; }
    if (modes[cs] == OUTPUT || modes[cs] == DOWN || modes[8] == OUTPUT ||
        modes[9] == OUTPUT || modes[10] == OUTPUT) { line("pin busy"); return; }
#ifdef XIAO
    result(spi_transfer(cs, count), count);
#else
    line("unavailable in QEMU");
#endif
}

int peripheral_command(const char *cmd, const char *args) {
    spaces(&args);
    if (same(cmd, "gpio")) gpio(args);
    else if (same(cmd, "i2c")) i2c(args);
    else if (same(cmd, "spi")) spi(args);
    else if (same(cmd, "adc")) {
        unsigned pin = pin_number(&args);
        if (pin > 5 || *args) line("pin unavailable");
        else if (modes[pin] == OUTPUT) line("pin busy");
#ifdef XIAO
        else adc_read(pin);
#else
        else line("unavailable in QEMU");
#endif
    } else return 0;
    return 1;
}
