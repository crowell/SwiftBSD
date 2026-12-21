// MPS2-AN386 LAN9118. The console polls both FIFOs in 32-bit mode.
#include "platform.h"
#include "net.h"

#define LAN(offset) (*(volatile unsigned *)(0x40200000u + (offset)))
#define RX_DATA    LAN(0x00)
#define TX_DATA    LAN(0x20)
#define RX_STATUS  LAN(0x40)
#define TX_STATUS  LAN(0x48)
#define TX_CFG     LAN(0x70)
#define RX_INFO    LAN(0x7c)
#define TX_INFO    LAN(0x80)
#define MAC_CMD    LAN(0xa4)
#define MAC_DATA   LAN(0xa8)

enum { FRAME = 1514 };
static unsigned packet[(FRAME + 3) / 4];

static void mac_write(unsigned index, unsigned value) {
    MAC_DATA = value;
    MAC_CMD = (1u << 31) | index;
    // QEMU completes a MAC CSR write synchronously.
}

void lan_init(void) {
    net_reset();
    mac_write(2, 0x0244);     // station address 02:53:42:53:44:02
    mac_write(3, 0x53425302);
    mac_write(1, (1 << 3) | (1 << 2)); // TXEN, RXEN
    TX_CFG = 1 << 1;                   // TX_ON
}

void lan_service(void) {
    if (RX_INFO & 0x00ff0000u) {
        unsigned status = RX_STATUS;
        unsigned size = (status >> 16) & 0x3fff;
        // Consume the entire FIFO record, including FCS and word padding.
        int valid = !(status & 0x8000) && size >= 18 && size <= FRAME + 4;
        for (unsigned i = 0; i < size; i += 4) {
            unsigned word = RX_DATA;
            if (valid && i < size - 4) packet[i / 4] = word;
        }
        if (valid) net_input((unsigned char *)packet, size - 4, milliseconds());
    }

    if (TX_INFO & 0x00ff0000u) (void)TX_STATUS;
    if ((TX_INFO & 0xffff) < sizeof packet + 8) return;
    unsigned n = net_output((unsigned char *)packet, FRAME, milliseconds());
    if (n < 14 || n > FRAME) return;
    TX_DATA = (1 << 13) | (1 << 12) | n; // first and last segment
    TX_DATA = n;
    for (unsigned i = 0; i < n; i += 4) TX_DATA = packet[i / 4];
}
