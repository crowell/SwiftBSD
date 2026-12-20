// Seeed XIAO nRF52840. Use UART0 in byte mode, without EasyDMA.
#include "platform.h"
#include "ble.h"

#define REG(address) (*(volatile unsigned int *)(address))
#define UART(offset) REG(0x40002000u + (offset))
#define P0 0x50000000u
#define P1 0x50000300u
#define OUTSET(port) REG((port) + 0x508)
#define OUTCLR(port) REG((port) + 0x50c)
#define PIN_CNF(port, pin) REG((port) + 0x700 + 4 * (pin))
#define RXDRDY UART(0x108)
#define TXDRDY UART(0x11c)
#define UART_ERROR UART(0x124)
#define ERRORSRC UART(0x480)
#define RESETREAS REG(0x40000400u)
#define HFCLKSTART REG(0x40000000u)
#define HFCLKSTAT REG(0x4000040cu)
#define TIMER1(offset) REG(0x40009000u + (offset))
#define NVIC_ISER0 REG(0xe000e100u)

enum { TX = 11, RX = 12, RED = 26, OUTPUT = 3, INPUT_PULLUP = 3 << 2 };

void board_led(int on) {
    // The RGB LED has a common anode. The charge LED is separate.
    if (on) OUTCLR(P0) = 1u << RED;
    else OUTSET(P0) = 1u << RED;
}

void board_aux_led(int on) {
    if (on) OUTCLR(P0) = 1u << 6;
    else OUTSET(P0) = 1u << 6;
}

void board_init(void) {
    // The UF2 bootloader checks the reset pin flag and leaves it for us.
    RESETREAS = RESETREAS;      // Clear accumulated causes by writing ones.

    // Stable UART timing needs the external crystal. The bootloader may
    // have already started it, so test the source and state, not an event.
    HFCLKSTART = 1;
    while ((HFCLKSTAT & 0x10001) != 0x10001) {}

    board_led(0);
    PIN_CNF(P0, RED) = OUTPUT;
    board_aux_led(0);
    PIN_CNF(P0, 6) = OUTPUT;

    UART(0x500) = 0;            // Disable the shared UART0/UARTE0 first.
    UART(0x308) = 0xffffffff;   // INTENCLR
    UART(0x200) = 0;            // SHORTS
    OUTSET(P1) = 1u << TX;      // Idle high before connecting the pins.
    PIN_CNF(P1, TX) = OUTPUT;
    PIN_CNF(P1, RX) = INPUT_PULLUP;
    UART(0x508) = 0xffffffff;   // Disconnect RTS and CTS.
    UART(0x510) = 0xffffffff;
    UART(0x50c) = 32 + TX;      // D6, P1.11
    UART(0x514) = 32 + RX;      // D7, P1.12
    UART(0x524) = 0x01d7e000;   // 115200 baud
    UART(0x56c) = 0;            // 8N1, no flow control
    RXDRDY = 0;
    TXDRDY = 0;
    UART_ERROR = 0;
    ERRORSRC = ERRORSRC;
    UART(0x500) = 4;            // ENABLE, legacy UART
    UART(0x304) = (1u << 2) | (1u << 9); // INTENSET: RXDRDY and ERROR
    UART(0x000) = 1;            // STARTRX
    UART(0x008) = 1;            // STARTTX

    // SysTick stops in WFI on the nRF52. TIMER1 runs during CPU sleep
    // and wakes the USB poller even with no UART input.
    TIMER1(0x004) = 1;          // STOP
    TIMER1(0x308) = ~0u;        // INTENCLR
    TIMER1(0x504) = 0;          // timer mode
    TIMER1(0x508) = 0;          // 16 bits
    TIMER1(0x510) = 4;          // 16 MHz / 2^4 = 1 MHz
    TIMER1(0x540) = 1000;       // CC[0], one millisecond
    TIMER1(0x200) = 1;          // COMPARE0 -> CLEAR
    TIMER1(0x00c) = 1;          // CLEAR
    TIMER1(0x140) = 0;          // EVENTS_COMPARE[0]
    TIMER1(0x304) = 1u << 16;   // INTENSET.COMPARE0
    NVIC_ISER0 = (1u << 2) | (1u << 9); // UARTE0_UART0 and TIMER1
    TIMER1(0x000) = 1;
}

void board_timer_irq(void) {
    TIMER1(0x140) = 0;
    (void)TIMER1(0x140); // read back before returning from the interrupt
    clock_tick();
}

void board_rx_irq(void) {
    if (UART_ERROR) {
        UART_ERROR = 0;
        ERRORSRC = ERRORSRC;
        rx_push(-2);
    }
    while (RXDRDY) {
        // Clear the event first. Reading RXD may immediately reassert it
        // if the six-byte FIFO has another character available.
        RXDRDY = 0;
        rx_push(UART(0x518) & 0xff);
    }
}

void board_write(unsigned char byte) {
    static int uart_failed;
    // Keep the USB and BLE event loops running during long file listings.
    static unsigned batch;
    if (!(++batch & 31)) {
        usb_service();
        ble_service();
    }
    usb_write(byte);
    // A stalled secondary UART must not prevent USB enumeration.
    if (uart_failed) return;
    TXDRDY = 0;
    UART(0x51c) = byte;
    unsigned limit = 100000;
    while (!TXDRDY && --limit) {}
    if (!limit) uart_failed = 1;
}
