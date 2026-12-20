#include "ble.h"
#include "platform.h"
#ifdef XIAO
#include "s140.h"
#endif

static int equal(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return *a == *b;
}

static void print(const char *s) {
    while (*s) uart_write(*s++);
}

#ifdef XIAO
enum { CAPACITY = 8, LIMIT = 20 };
struct message { unsigned char bytes[LIMIT]; unsigned size; };
static struct message queue[CAPACITY];
static unsigned head, count, lost, last_error;

void ble_receive(const unsigned char *data, unsigned len) {
    if (!len) { // End of a connection. Never pass data between sessions.
        head = count = lost = 0;
        return;
    }
    if (len > LIMIT || count == CAPACITY) { ++lost; return; }
    struct message *m = &queue[(head + count++) % CAPACITY];
    for (unsigned i = 0; i < len; ++i) m->bytes[i] = data[i];
    m->size = len;
}

void ble_service(void) {
    unsigned error = s140_poll();
    if (error) last_error = error;
}

static void number(unsigned n) {
    if (n >= 10) number(n / 10);
    uart_write('0' + n % 10);
}

// The normal UART mirror periodically drains the BLE queue. Use USB directly
// here so reporting progress cannot reenter an unfinished S140 operation.
static void trace_step(const char *step) {
    const char *prefix = "ble step ";
    while (*prefix) usb_write(*prefix++);
    while (*step) usb_write(*step++);
    usb_write('\r');
    usb_write('\n');
    usb_flush();
}

static void status(void) {
    static const char *const names[] = { "off", "advertising", "connected", "subscribed", "failed" };
    print("ble: ");
    print(names[s140_status()]);
    print(", queued "); number(count);
    print(", dropped "); number(lost);
    if (last_error) { print(", error "); number(last_error); }
    uart_write('\n');
}

static void receive(void) {
    if (!count) { print("ble: empty\n"); return; }
    const struct message *m = &queue[head];
    static const char hex[] = "0123456789abcdef";
    print("ble: ");
    for (unsigned i = 0; i < m->size; ++i) {
        unsigned char c = m->bytes[i];
        if (c >= 32 && c <= 126 && c != '\\') uart_write(c);
        else {
            print("\\x");
            uart_write(hex[c >> 4]);
            uart_write(hex[c & 15]);
        }
    }
    uart_write('\n');
    head = (head + 1) % CAPACITY;
    --count;
}
#else
void ble_service(void) {}
#endif

int ble_command(const char *cmd, const char *args) {
    if (!equal(cmd, "ble")) return 0;
#ifdef XIAO
    ble_service();
    int trace = equal(args, "on trace");
    if (trace || equal(args, "on") || equal(args, "off")) {
        int on = trace || equal(args, "on");
        if (!on || s140_status() == S140_OFF || s140_status() == S140_FAILED) {
            ble_receive(0, 0);
            usb_flush();
            last_error = on ? s140_start(trace ? trace_step : 0) : s140_stop();
        }
        status();
    } else if (!*args || equal(args, "status")) status();
    else if (equal(args, "recv")) receive();
    else if (args[0] == 's' && args[1] == 'e' && args[2] == 'n' &&
             args[3] == 'd' && args[4] == ' ') {
        args += 5;
        while (*args == ' ') ++args;
        unsigned size = 0;
        while (args[size]) ++size;
        if (!size || size > LIMIT) print("ble: send 1..20 bytes\n");
        else if (s140_status() != S140_SUBSCRIBED) print("ble: no subscriber\n");
        else {
            unsigned error = s140_send((const unsigned char *)args, size);
            if (error) { print("ble: send error "); number(error); uart_write('\n'); }
            else print("ble: sent\n");
        }
    } else print("usage: ble [on|off|status|recv|send TEXT]\n");
#else
    (void)args;
    print("ble: unavailable in QEMU\n");
#endif
    return 1;
}
