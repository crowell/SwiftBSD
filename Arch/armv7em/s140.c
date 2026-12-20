// Seeed XIAO nRF52840, factory S140 7.3.0 only. This file describes the small
// subset of the ARM EABI used by our one peripheral link. No SDK is linked.
// https://docs.nordicsemi.com/r/bundle/s140_v7.3.0_api/
// See SDM, SoC, BLE common, GAP and GATTS enumerations and data structures.
#include "s140.h"
#include "platform.h"
#include <stddef.h>
#include <stdint.h>

#define REG(a) (*(volatile unsigned *)(a))
#define VTOR REG(0xe000ed08u)
#ifndef S140_POWER_BASE
#define S140_POWER_BASE 0x40000000u // QEMU tests substitute a RAM register bank.
#endif
#define LFCLKSTAT REG(S140_POWER_BASE + 0x418)
#define LFCLKSTART REG(S140_POWER_BASE + 0x008)
#define LFCLKSRC REG(S140_POWER_BASE + 0x518)
#define HFCLKSTART REG(S140_POWER_BASE)
#define HFCLKSTAT REG(S140_POWER_BASE + 0x40c)
#define USBREGSTATUS REG(S140_POWER_BASE + 0x438)

enum { NOT_FOUND = 5, NOT_SUPPORTED = 6, INVALID_STATE = 8, INVALID_LENGTH = 9,
       TIMEOUT = 13, MTU = 23, PAYLOAD = MTU - 3, NO_LINK = 0xffff };
enum { OPEN = 0x11, STACK = 2, VARIABLE = 1, WRITE = 12, NOTIFY = 16 };

struct uuid { uint16_t id; uint8_t type; };
struct permissions { uint8_t read, write, flags; };
struct attribute {
    const struct uuid *uuid;
    const struct permissions *permissions;
    uint16_t initial, offset, maximum;
    uint8_t *value;
};
struct characteristic {
    uint8_t properties, extended;
    const uint8_t *description;
    uint16_t maximum, length;
    const void *format;
    const struct permissions *user, *cccd, *sccd;
};
struct handles { uint16_t value, user, cccd, sccd; };
struct notification {
    uint16_t handle;
    uint8_t type;
    uint16_t offset;
    uint16_t *length;
    const uint8_t *data;
};
struct advertising {
    uint8_t type, flags;
    const void *peer;
    uint32_t interval;
    uint16_t duration;
    uint8_t count, channel_mask[5], filter, primary_phy, secondary_phy, options;
};
struct packet { uint8_t *data; uint16_t length; };
struct packets { struct packet advertisement, response; };

// All handled events have a common header and connection handle. The GATTS
// parameter union is 16-bit aligned. Only WRITE uses its payload here.
struct event {
    uint16_t id, size, connection;
    uint16_t handle;
    struct uuid uuid;
    uint8_t operation, authorized;
    uint16_t offset, length;
    uint8_t data[PAYLOAD];
};
_Static_assert(sizeof(struct advertising) == 24 && sizeof(struct packets) == 16, "GAP ABI");
_Static_assert(sizeof(struct attribute) == 20 && offsetof(struct characteristic, cccd) == 20,
               "GATTS characteristic ABI");
_Static_assert(sizeof(struct notification) == 16 && offsetof(struct event, data) == 18,
               "GATTS event ABI");

// All calls take at most four words (r0-r3) and return the status in r0.
#define SVC(fn, number, ...) \
    static __attribute__((naked)) unsigned fn(__VA_ARGS__) { \
        __asm__ volatile("svc #" #number "\n bx lr"); \
    }
typedef void (*fault_fn)(unsigned, unsigned, unsigned);
SVC(sd_enable,       0x10, const void *lfclk, fault_fn fault)
SVC(sd_disable,      0x11, void)
SVC(sd_enabled,      0x12, uint8_t *enabled)
SVC(sd_vectors,      0x13, unsigned address)
SVC(hfclk_request,   0x42, void)
SVC(hfclk_running,   0x44, unsigned *running)
SVC(soc_event,       0x4b, unsigned *event)
SVC(usb_status,      0x50, unsigned *status)
SVC(ble_enable,      0x60, unsigned *app_ram)
SVC(ble_event,       0x61, void *data, uint16_t *size)
SVC(add_uuid,        0x62, const uint8_t *base, uint8_t *type)
SVC(memory_reply,    0x66, unsigned link, const void *memory)
SVC(configure_adv,   0x72, uint8_t *handle, const struct packets *data, const struct advertising *params)
SVC(start_adv,       0x73, unsigned handle, unsigned tag)
SVC(update_params,   0x75, unsigned link, const void *params)
SVC(disconnect,      0x76, unsigned link, unsigned reason)
SVC(set_name,        0x7c, const uint8_t *mode, const uint8_t *name, unsigned size)
SVC(pairing_reply,   0x7f, unsigned link, unsigned status, const void *params, void *keys)
SVC(security_reply,  0x86, unsigned link, const void *enc, const void *id, const void *sign)
SVC(update_phy,      0x8f, unsigned link, const uint8_t *phys)
SVC(update_length,   0x90, unsigned link, const void *params, void *limits)
SVC(add_service,     0xa8, unsigned kind, const struct uuid *id, uint16_t *handle)
SVC(add_char,        0xaa, unsigned service, const struct characteristic *info,
                           const struct attribute *attr, struct handles *handles)
SVC(notify,          0xae, unsigned link, const struct notification *params)
SVC(set_attributes,  0xb1, unsigned link, const void *data, unsigned length, unsigned flags)
SVC(exchange_mtu,    0xb5, unsigned link, unsigned mtu)

// A hardware reset can preserve SRAM. Record only the startup step. Never
// use the retained value for control flow or store pointers across resets.
static volatile unsigned stage __attribute__((section(".noinit")));
enum { ENABLING = 0x53440001, REQUESTING, WAITING, CLOCK_READY, CONFIGURING };
const char *s140_interrupted(void) {
    switch (stage) {
    case ENABLING: return "sd_softdevice_enable";
    case REQUESTING: return "sd_clock_hfclk_request";
    case WAITING: return "sd_clock_hfclk_is_running";
    case CLOCK_READY: return "USB after clock handover";
    case CONFIGURING: return "BLE configuration";
    default: return NULL;
    }
}

static unsigned state, enabled, saved_vectors;
static uint8_t adv_handle;
static uint16_t connection;
static struct handles rx, tx;

unsigned s140_status(void) { return state; }

unsigned s140_usb_power(void) {
    // POWER and CLOCK become restricted peripherals while the SD is enabled.
    if (!enabled) return USBREGSTATUS;
    unsigned value = 0;
    return usb_status(&value) ? 0 : value;
}

static void set_vectors(unsigned address) {
    VTOR = address;
    __asm__ volatile("dsb\nisb" ::: "memory");
}

static void fault(unsigned id, unsigned pc, unsigned info) {
    (void)id; (void)pc; (void)info;
    // S140 cannot recover from a fault. Reset into the radio-off boot path.
    __asm__ volatile("dsb" ::: "memory");
    REG(0xe000ed0cu) = 0x05fa0004;
    for (;;) __asm__ volatile("dsb\nwfi");
}

unsigned s140_stop(void) {
    state = S140_OFF;
    connection = NO_LINK;
    if (!enabled) return 0;
    // Disables all radio activity and releases the SD's hardware resources.
    unsigned error = sd_disable();
    if (error) {
        state = S140_FAILED;
        return error;
    }
    enabled = 0;
    HFCLKSTART = 1; // Keep the USB/UART clock on after releasing S140.
    set_vectors(saved_vectors);
    for (unsigned i = 0; i < 1000000; ++i)
        if ((HFCLKSTAT & 0x10001) == 0x10001) return 0;
    return TIMEOUT;
}

static unsigned advertise(void) {
    connection = NO_LINK;
    unsigned error = start_adv(adv_handle, 0); // default connection configuration
    state = error ? S140_FAILED : S140_ADVERTISING;
    return error;
}

static unsigned keep_crystal_running(void) {
    // SD clock requests are asynchronous. Confirm HFXO before resuming USB.
    stage = REQUESTING;
    unsigned error = hfclk_request();
    if (error) return error;
    stage = WAITING;
    for (unsigned i = 0; i < 16384; ++i) {
        unsigned running = 0;
        error = hfclk_running(&running);
        if (error || running) return error;
    }
    return TIMEOUT;
}

static unsigned configure(s140_trace_fn trace) {
    // The SoftDevice retains both advertising buffers. Put the complete
    // 128-bit NUS service UUID in the advertisement and name in scan response.
    static uint8_t advertisement[] = {
        2, 1, 6, 17, 7,
        0x9e, 0xca, 0xdc, 0x24, 0x0e, 0xe5, 0xa9, 0xe0,
        0x93, 0xf3, 0xa3, 0xb5, 1, 0, 0x40, 0x6e
    };
    static uint8_t response[] = "\x0b\x09" "SwiftBSD-M";
    static const struct packets packets = {
        { advertisement, sizeof advertisement }, { response, sizeof response - 1 }
    };
    static const struct advertising params = {
        .type = 1, .interval = 160, .primary_phy = 1, .secondary_phy = 1
    }; // Connectable, scannable, undirected, 100 ms, no timeout.
    static const uint8_t no_write = 0, base[16] = {
        0x9e, 0xca, 0xdc, 0x24, 0x0e, 0xe5, 0xa9, 0xe0,
        0x93, 0xf3, 0xa3, 0xb5, 0, 0, 0x40, 0x6e
    };
    static const struct permissions cccd = { OPEN, OPEN, STACK };
    static const struct permissions writable = { 0, OPEN, STACK | VARIABLE };
    static const struct permissions private = { 0, 0, STACK | VARIABLE };
    static const struct characteristic input = { .properties = WRITE };
    static const struct characteristic output = { .properties = NOTIFY, .cccd = &cccd };
    struct uuid id = { .id = 1 };
    struct attribute attr = { .uuid = &id, .permissions = &writable, .maximum = PAYLOAD };
    uint16_t service;
    extern unsigned data_start;
    unsigned app_ram = (unsigned)&data_start;

    unsigned error = keep_crystal_running();
    stage = CLOCK_READY;
    if (!error && trace) trace("clock ready, enabling BLE");
    stage = CONFIGURING;
    if (!error) error = ble_enable(&app_ram);
    if (!error && trace) trace("configuring GAP");
    if (!error) error = set_name(&no_write, response + 2, sizeof response - 3);
    if (!error) error = add_uuid(base, &id.type);
    if (!error && trace) trace("adding service");
    if (!error) error = add_service(1, &id, &service);
    id.id = 2;
    if (!error) error = add_char(service, &input, &attr, &rx);
    id.id = 3;
    attr.permissions = &private;
    if (!error) error = add_char(service, &output, &attr, &tx);
    adv_handle = 0xff;
    if (!error && trace) trace("configuring advertising");
    if (!error) error = configure_adv(&adv_handle, &packets, &params);
    return error ? error : advertise();
}

// The bootloader can leave LFXO running. Passing NULL to sd_enable would
// request LFRC even if CLOCK is already running from the external crystal.
// Match a live source. Start the internal RC with a bounded wait if idle.
struct lf_config { uint8_t source, interval, temp_interval, accuracy; };
static unsigned enable_stack(s140_trace_fn trace) {
    static const struct lf_config xtal = {1, 0, 0, 0}; // crystal, 250 ppm
    static const struct lf_config rc = {0, 16, 2, 1};  // calibrated RC, 500 ppm
    unsigned status = LFCLKSTAT;
    if (!(status & 0x10000)) {
        if (trace) trace("starting LFRC");
        LFCLKSRC = 0;
        LFCLKSTART = 1;
        unsigned limit = 1000000;
        while (!((status = LFCLKSTAT) & 0x10000) && --limit) {}
        if (!limit) return TIMEOUT;
    }
    unsigned source = status & 3;
    if (source > 1) return NOT_SUPPORTED;
    if (trace) trace(source ? "enabling SoftDevice with LFXO" : "enabling SoftDevice with LFRC");
    stage = ENABLING;
    return sd_enable(source ? &xtal : &rc, fault);
}

unsigned s140_start(s140_trace_fn trace) {
    if (enabled) return INVALID_STATE;
    stage = 0;
    // Refuse an unknown SVC ABI before changing VTOR. Read SD_SIZE, SD_ID
    // and SD_VERSION from the SoftDevice info block after the 4 KiB MBR.
    if (REG(0x3008u) != 0x27000 || REG(0x3010u) != 140 || REG(0x3014u) != 7003000) {
        state = S140_FAILED;
        return NOT_SUPPORTED;
    }
    saved_vectors = VTOR;
    // The UF2 loader installs the MBR -> SoftDevice route at reset. Never
    // issue an SVC to an unknown target or let a timer race the handover.
    unsigned target = REG(0x20000000u);
    if (trace) {
        static char line[] = "MBR 0x00000000, VTOR 0x00000000";
        for (unsigned i = 0; i < 8; ++i) {
            const char *hex = "0123456789abcdef";
            line[13 - i] = hex[(target >> (4 * i)) & 15];
            line[30 - i] = hex[(saved_vectors >> (4 * i)) & 15];
        }
        trace(line);
    }
    if (target != 0x1000 || saved_vectors != 0x27000) {
        state = S140_FAILED;
        return INVALID_STATE;
    }
    if (trace) trace("checking S140 dispatch");
    uint8_t running = 0;
    unsigned key = app_lock();
    set_vectors(0);
    unsigned error = sd_enabled(&running);
    if (!error && running) error = INVALID_STATE;
    if (!error) error = sd_vectors(saved_vectors);
    if (error) set_vectors(saved_vectors);
    app_unlock(key);
    if (!error) error = enable_stack(trace);
    if (!error) {
        enabled = 1;
        // Request HFXO immediately, before any more USB transactions.
        error = configure(trace);
        stage = 0;
        if (!error) {
            if (trace) trace("advertising");
            return 0;
        }
        s140_stop();
    } else {
        set_vectors(saved_vectors);
    }
    stage = 0;
    state = S140_FAILED;
    return error;
}

unsigned s140_send(const unsigned char *data, unsigned len) {
    if (state != S140_SUBSCRIBED) return INVALID_STATE;
    if (!data || !len || len > PAYLOAD) return INVALID_LENGTH;
    uint16_t count = len;
    const struct notification n = { .handle = tx.value, .type = 1, .length = &count, .data = data };
    return notify(connection, &n);
}

static unsigned handle_event(const struct event *event, unsigned size) {
    unsigned link = event->connection;
    static const uint8_t auto_phy[] = { 0, 0 };
    if (event->id == 0x10) { // GAP connected
        connection = link;
        state = S140_CONNECTED;
        return set_attributes(link, NULL, 0, 0); // no saved CCCDs
    }
    if (connection == NO_LINK || link != connection) return 0;
    switch (event->id) {
    case 0x01: return memory_reply(link, NULL); // decline queued writes
    case 0x11: // disconnected
        ble_receive(NULL, 0);
        return advertise();
    case 0x13: return pairing_reply(link, 0x85, NULL, NULL); // pairing unsupported
    case 0x14: return security_reply(link, NULL, NULL, NULL);
    case 0x1f: return update_params(link, NULL);
    case 0x21: return update_phy(link, auto_phy);
    case 0x23: return update_length(link, NULL, NULL);
    case 0x50: // GATTS write
        if (size < offsetof(struct event, data) || event->offset ||
            event->length > PAYLOAD || size < offsetof(struct event, data) + event->length)
            break;
        if (event->handle == tx.cccd && event->length == 2)
            state = (event->data[0] & 1) ? S140_SUBSCRIBED : S140_CONNECTED;
        else if (event->handle == rx.value && event->length)
            ble_receive(event->data, event->length);
        break;
    case 0x52: return set_attributes(link, NULL, 0, 0); // attributes missing
    case 0x55: return exchange_mtu(link, MTU);
    case 0x56: return disconnect(link, 0x13); // GATTS timeout
    }
    return 0;
}

unsigned s140_poll(void) {
    if (state == S140_OFF || state == S140_FAILED) return 0;
    // SWI2/SD_EVT stays masked. Drain both queues from thread mode, bounding
    // each pass so a busy central cannot starve the local USB console.
    static union { uint32_t words[128]; struct event event; } buffer;
    for (unsigned i = 0; i < 8; ++i) {
        unsigned event;
        unsigned error = soc_event(&event);
        if (error == NOT_FOUND) break;
        if (error) return error;
    }
    for (unsigned i = 0; i < 8; ++i) {
        uint16_t size = sizeof buffer;
        unsigned error = ble_event(&buffer, &size);
        if (error == NOT_FOUND) break;
        if (error) return error;
        if (size < 6) return INVALID_LENGTH;
        error = handle_event(&buffer.event, size);
        if (error) return error;
    }
    return 0;
}
