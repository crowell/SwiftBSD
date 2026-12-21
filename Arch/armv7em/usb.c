// nRF52840 USBD, full-speed CDC ACM and ECM. Only the foreground console touches
// USBD. Polling at each input byte and each TIMER1 wake keeps EasyDMA
// serialized, with no USB operations from interrupt context.
#include "cdc.h"
#include "net.h"
#include "platform.h"
#include "s140.h"

#define REG(address) (*(volatile uint32_t *)(address))
#define POWER_USBREGSTATUS s140_usb_power()
#define USBD(off) REG(0x40027000u + (off))
#define EP0RCVOUT USBD(0x04c)
#define EP0STATUS USBD(0x050)
#define EP0STALL USBD(0x054)
#define USBRESET USBD(0x100)
#define EP0DATADONE USBD(0x128)
#define EP0SETUP USBD(0x15c)
#define EVENTCAUSE USBD(0x400)
#define EPDATASTATUS USBD(0x46c)
#define SIZE_OUT(ep) USBD(0x4a0 + 4 * (ep))
#define ENABLE USBD(0x500)
#define USBPULLUP USBD(0x504)
#define DTOGGLE USBD(0x50c)
#define EPINEN USBD(0x510)
#define EPOUTEN USBD(0x514)
#define EPSTALL USBD(0x518)
#define LOWPOWER USBD(0x52c)
enum { SUSPEND = 1 << 8, RESUME = 1 << 9, AWAKE = 1 << 10, READY = 1 << 11 };

static struct cdc_state cdc;
static struct ecm_frame eth_rx, eth_tx;
static int eth_busy, notify_busy;
static enum { DETACHED, POWERING, CONNECTED } link_state;
static int opened, announce, tx_busy;
static uint8_t tx[512], rx[64];
static unsigned tx_head, tx_tail, rx_pos, rx_count;
static const uint8_t *control;
static int remaining;
static _Alignas(4) uint8_t packet[64];

unsigned usb_network_state(void) {
    if (link_state != CONNECTED) return 0;
    return cdc.configured | (cdc.network << 1) | (cdc.filter_set << 2);
}

static void reset_ethernet(void) {
    eth_rx.size = eth_tx.size = eth_tx.sent = 0;
    eth_busy = 0;
    net_reset();
}

static void disconnect(void) {
    if (link_state == CONNECTED) reset_ethernet();
    if (link_state == CONNECTED && !LOWPOWER) USBPULLUP = 0;
    ENABLE = 0;
    link_state = DETACHED;
    opened = announce = 0;
}

// Nordic nRF52840 anomalies 171 and 187. Keep the CPU awake through the
// ready acknowledgement. A timeout leaves the GPIO console available.
static int power_up(int resume) {
    unsigned ack = resume ? AWAKE : READY;
    EVENTCAUSE = ack;
    if (!REG(0x4006ec00u)) REG(0x4006ec00u) = 0x9375;
    if (!resume) REG(0x4006ed14u) = 3;
    REG(0x4006ec14u) = 0xc0;
    REG(0x4006ec00u) = 0x9375;
    if (resume) LOWPOWER = 0;
    else ENABLE = 1;
    unsigned limit = 100000;
    while (!(EVENTCAUSE & ack) && --limit) {}
    EVENTCAUSE = ack;
    if (!REG(0x4006ec00u)) REG(0x4006ec00u) = 0x9375;
    REG(0x4006ec14u) = 0;
    if (!resume) REG(0x4006ed14u) = 0;
    REG(0x4006ec00u) = 0x9375;
    return limit != 0;
}

// A transfer moves one packet between RAM and the endpoint FIFO. Its
// completion is distinct from the host ACK, which may never arrive.
static int dma(unsigned ep, int in, unsigned count) {
    unsigned desc = (in ? 0x600 : 0x700) + ep * 20;
    unsigned end = (in ? 0x108 : 0x130) + ep * 4;
    USBD(desc) = (uintptr_t)packet;
    USBD(desc + 4) = count;
    USBD(end) = 0;
    USBD(0xc1c) = 0x82; // Nordic anomaly 199
    __asm__ volatile("dmb" ::: "memory");
    USBD((in ? 4 : 0x28) + ep * 4) = 1;
    unsigned limit = 100000;
    while (!USBD(end) && --limit) {}
    __asm__ volatile("dmb" ::: "memory");
    USBD(0xc1c) = 0;
    if (!limit || USBD(desc + 8) != count) {
        disconnect();
        return 0;
    }
    return 1;
}

static void unstall(unsigned address) {
    EPSTALL = address;
    DTOGGLE = address; // select before forcing DATA0
    DTOGGLE = address | (1 << 8);
}

static void configure(void) {
    EPINEN = EPOUTEN = 1;
    EPDATASTATUS = EPDATASTATUS;
    tx_head = tx_tail = rx_pos = rx_count = 0;
    opened = announce = tx_busy = notify_busy = 0;
    reset_ethernet();
    if (cdc.configured) {
        EPINEN = 7 | (1 << 4); // EP4 notifications are active even with data alt 0
        EPOUTEN = 3;
        unstall(0x01);
        unstall(0x81);
        unstall(0x82);
        unstall(0x84);
        SIZE_OUT(1) = 0; // allow the first bulk OUT
    }
}

// SET_INTERFACE on the Ethernet data interface must leave the console alone.
static void ethernet_alt(void) {
    EPINEN &= ~(1u << 3);
    EPOUTEN &= ~(1u << 3);
    EPDATASTATUS = (1 << 3) | (1 << 19);
    reset_ethernet();
    if (cdc.network) {
        EPINEN |= 1 << 3;
        EPOUTEN |= 1 << 3;
        unstall(0x03);
        unstall(0x83);
        SIZE_OUT(3) = 0;
    }
}

static void reset_bus(void) {
    cdc_reset(&cdc);
    configure();
    remaining = 0;
    EP0DATADONE = 0;
}

static void control_packet(void) {
    unsigned count = remaining > 64 ? 64 : (unsigned)remaining;
    for (unsigned i = 0; i < count; ++i) packet[i] = control[i];
    control += count;
    remaining -= count;
    dma(0, 1, count);
}

static void setup_request(void) {
    uint8_t setup[8];
    EP0SETUP = 0;
    EP0DATADONE = 0;
    for (unsigned i = 0; i < 8; ++i) setup[i] = USBD(0x480 + 4 * i);
    int was_dtr = cdc.dtr;
    remaining = cdc_setup(&cdc, setup, &control);
    switch (remaining) {
    case CDC_STALL: EP0STALL = 1; return;
    case CDC_ADDRESS: return; // entirely handled by hardware
    case CDC_LINE_OUT:
        USBD(0x700) = (uintptr_t)packet;
        USBD(0x704) = sizeof cdc.line;
        EP0RCVOUT = 1;
        return;
    case CDC_HALT: EPSTALL = setup[4] | (1 << 8); break;
    case CDC_CLEAR: unstall(setup[4]); break;
    case 0:
        if (setup[0] == 0 && setup[1] == 9) configure();
        if (setup[0] == 1 && setup[1] == 11 && setup[4] == ECM_DATA) ethernet_alt();
        if (cdc.dtr != was_dtr) {
            opened = announce = cdc.dtr;
            tx_head = tx_tail = rx_count = rx_pos = 0;
        }
        break;
    default:
        control_packet();
        return;
    }
    EP0STATUS = 1;
}

static void control_ack(void) {
    EP0DATADONE = 0;
    if (remaining > 0) {
        control_packet();
        return;
    }
    if (remaining == CDC_LINE_OUT) {
        unsigned n = SIZE_OUT(0);
        if (n != sizeof cdc.line) {
            EP0STALL = 1;
            return;
        }
        if (!dma(0, 0, n)) return;
        for (unsigned i = 0; i < n; ++i) cdc.line[i] = packet[i];
        remaining = 0;
    }
    EP0STATUS = 1;
}

// Each poll accepts at most one packet per direction. No endpoint waits for
// host traffic, and only a short OUT (including a ZLP) completes a frame.
static void ethernet_service(unsigned data) {
    if (data & (1 << 4)) {
        EPDATASTATUS = 1 << 4;
        notify_busy = 0;
    }
    if (!notify_busy && !(cdc.halted & CDC_IN4) && cdc.notify) {
        unsigned n = ecm_notify(&cdc, packet);
        if (!dma(4, 1, n)) return;
        notify_busy = 1;
    }
    if (!cdc.network) return;
    if (data & (1 << 3)) {
        EPDATASTATUS = 1 << 3;
        eth_busy = 0;
    }
    if ((data & (1 << 19)) && !(cdc.halted & CDC_OUT3)) {
        unsigned n = SIZE_OUT(3);
        if (n > ECM_PACKET) { disconnect(); return; }
        EPDATASTATUS = 1 << 19;
        if (!n) SIZE_OUT(3) = 0; // rearm without starting an empty OUT DMA
        else if (!dma(3, 0, n)) return;
        unsigned size = ecm_receive(&eth_rx, packet, n);
        if (size) net_input(eth_rx.data, size, milliseconds());
    }
    if (eth_busy || (cdc.halted & CDC_IN3)) return;
    if (!eth_tx.size) {
        unsigned n = net_output(eth_tx.data, ECM_FRAME, milliseconds());
        if (n < 14 || n > ECM_FRAME || !ecm_accepts(&cdc, eth_tx.data)) return;
        eth_tx.size = n;
    }
    unsigned n = ecm_transmit(&eth_tx, packet);
    if (!dma(3, 1, n)) return;
    eth_busy = 1;
}

void usb_service(void) {
    if (!(POWER_USBREGSTATUS & 1)) {
        if (link_state != DETACHED) disconnect();
        return;
    }
    if (link_state == DETACHED) {
        // Also handle a software reset or handoff from the USB bootloader.
        disconnect();
        unsigned limit = 100000;
        while (ENABLE && --limit) {}
        if (!limit || !power_up(0)) { disconnect(); return; }
        USBD(0x200) = 0; // no shortcuts
        USBD(0x308) = ~0u; // INTENCLR
        USBRESET = EP0SETUP = 0;
        EVENTCAUSE = EVENTCAUSE;
        reset_bus();
        link_state = POWERING;
    }
    // USBPULLUP and the endpoint registers are inaccessible in LOWPOWER.
    if (link_state == POWERING) {
        if ((POWER_USBREGSTATUS & 3) == 3) {
            USBPULLUP = 1;
            link_state = CONNECTED;
        }
        return;
    }
    USBD(0x158) = 0; // EVENTS_USBEVENT
    unsigned events = EVENTCAUSE;
    EVENTCAUSE = events;
    if (LOWPOWER && (USBRESET || (events & RESUME))) {
        if (!power_up(1)) { disconnect(); return; }
    }
    if (USBRESET) {
        USBRESET = 0;
        reset_bus();
    } else if (cdc.configured && (events & SUSPEND) && !(events & RESUME)) {
        LOWPOWER = 1;
    }
    if (LOWPOWER) return;
    if (EP0SETUP) setup_request();
    else if (EP0DATADONE) control_ack();
    if (link_state != CONNECTED || !cdc.configured || USBRESET) return;

    USBD(0x160) = 0; // EVENTS_EPDATA
    unsigned data = EPDATASTATUS;
    if (data & 2) {
        EPDATASTATUS = 2;
        tx_busy = 0;
    }
    if (!tx_busy && tx_head != tx_tail && !(cdc.halted & CDC_IN1)) {
        // Short packets let the host complete a read without waiting for a ZLP.
        unsigned count = 0;
        while (count < 63 && tx_tail != tx_head) packet[count++] = tx[tx_tail++ % sizeof tx];
        if (!dma(1, 1, count)) return;
        tx_busy = 1;
    }
    if ((data & (1 << 17)) && rx_pos == rx_count && !(cdc.halted & CDC_OUT1)
        && tx_head - tx_tail < sizeof tx / 2) {
        unsigned n = SIZE_OUT(1);
        if (n > sizeof rx) { disconnect(); return; }
        EPDATASTATUS = 1 << 17;
        if (!dma(1, 0, n)) return;
        for (unsigned i = 0; i < n; ++i) rx[i] = packet[i];
        rx_pos = 0;
        rx_count = n;
        if (n && !opened) opened = announce = 1; // terminals that omit DTR
    }
    ethernet_service(data);
}

int usb_read(void) {
    usb_service();
    if (!opened) return -1;
    if (announce) {
        announce = 0;
        const char *stage = s140_interrupted();
        if (stage) {
            const char *prefix = "Previous BLE startup interrupted at ";
            while (*prefix) usb_write(*prefix++);
            while (*stage) usb_write(*stage++);
            usb_write('\r');
            usb_write('\n');
        }
        return -3;
    }
    if (rx_pos == rx_count || tx_head - tx_tail >= sizeof tx / 2) return -1;
    return rx[rx_pos++];
}

void usb_write(unsigned char byte) {
    if (!opened) return;
    if (tx_head - tx_tail >= sizeof tx) {
        // A directory or file can exceed the ring. Drain while the host
        // accepts data, without hanging the UART console on a stalled link.
        unsigned start = milliseconds();
        while (opened && tx_head - tx_tail >= sizeof tx) {
            usb_service();
            if (milliseconds() - start >= 100) { opened = 0; return; }
        }
    }
    if (opened) tx[tx_head++ % sizeof tx] = byte;
}

void usb_flush(void) {
    unsigned start = milliseconds();
    unsigned limit = 100000;
    while (opened && (tx_head != tx_tail || tx_busy) && milliseconds() - start < 50 && --limit)
        usb_service();
}

void usb_finish(void) {
    usb_flush();
    if (link_state != DETACHED) disconnect();
}
