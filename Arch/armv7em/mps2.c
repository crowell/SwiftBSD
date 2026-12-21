// ARM MPS2 AN386 in QEMU. CMSDK APB UART0, RX on interrupt 0.
#include "platform.h"

#define UART(offset) (*(volatile unsigned *)(0x40004000u + (offset)))
#define LEDS (*(volatile unsigned *)0x40028000u)

void board_init(void) {
    lan_init();
    UART(0x10) = 217; // 25 MHz / 115200
    UART(0x08) = 11;   // TX, RX, RX interrupt
    *(volatile unsigned *)0xe000e100u = 1; // NVIC ISER0
}

void board_rx_irq(void) {
    UART(0x0c) = 2;
    if (UART(0x04) & 2) rx_push(UART(0x00) & 0xff);
}

void board_write(unsigned char byte) {
    while (UART(0x04) & 1) {}
    UART(0x00) = byte;
}

void board_led(int on) {
    LEDS = (LEDS & ~1u) | (unsigned)on;
}

void board_aux_led(int on) {
    LEDS = (LEDS & ~2u) | ((unsigned)on << 1);
}
