#include "platform.h"
#include "ble.h"
#include "process.h"

#define REG(addr) (*(volatile unsigned *)(addr))
#define SYST_CSR REG(0xe000e010u)
#define SYST_RVR REG(0xe000e014u)
#define SYST_CVR REG(0xe000e018u)
#define SCB_ICSR REG(0xe000ed04u)
#define SCB_VTOR REG(0xe000ed08u)
#define SCB_AIRCR REG(0xe000ed0cu)

#ifdef XIAO
#define RX_IRQ 2
#else
#define CLOCK_HZ 25000000
#define RX_IRQ 0
#endif

extern unsigned stack_top, data_load, data_start, data_end, bss_start, bss_end;


static volatile unsigned ticks;
void clock_tick(void) { ticks++; task_request_switch(); }
unsigned milliseconds(void) { return ticks; }

// The UF2 loader may have left a different stack or interrupt mask active.
__attribute__((naked)) void reset(void) {
    __asm__ volatile(
        "cpsid i\n"
        "movs r0, #0\n"
        "msr control, r0\n"
        "isb\n"
        "msr basepri, r0\n"
        "ldr r0, =stack_top\n"
        "mov sp, r0\n"
        "b start\n");
}

void power_off(void) {
    __asm__ volatile("cpsid i");
    for (;;) __asm__ volatile("wfi");
}

void reboot(void) {
#ifdef XIAO
    usb_finish();
#endif
    __asm__ volatile("dsb");
    SCB_AIRCR = 0x05fa0004; // VECTKEY | SYSRESETREQ
    __asm__ volatile("dsb");
    power_off();
}

__attribute__((used, section(".vectors")))
static const void *const vectors[64] = {
    [0] = &stack_top, [1] = reset, [2] = power_off, [3 ... 6] = fault_entry,
    [7 ... 10] = power_off, [11] = svc_entry, [12 ... 13] = power_off, [14] = task_switch,
#ifdef XIAO
    [16 + 9] = board_timer_irq, // TIMER1
#else
    [15] = clock_tick,
#endif
    [16 + RX_IRQ] = board_rx_irq,
};

void start(void) {
    SYST_CSR = 0;
    for (unsigned i = 0; i < 2; ++i) {
        REG(0xe000e180u + 4*i) = ~0u; // disable external interrupts
        REG(0xe000e280u + 4*i) = ~0u; // clear pending interrupts
    }
    SCB_ICSR = (1u << 25) | (1u << 27); // clear SysTick and PendSV
    SCB_VTOR = (unsigned)vectors;
    REG(0xe000ed88u) &= ~(15u << 20); // CP10/11 off, basic frames only
    REG(0xe000ed24u) |= 7u << 16; // MemManage, BusFault, UsageFault
    *(volatile unsigned char *)0xe000ed1fu = 4 << 5; // SVC
    __asm__ volatile("dsb\nisb" ::: "memory");
    unsigned *src = &data_load;
    for (unsigned *dst = &data_start; dst < &data_end;) *dst++ = *src++;
    for (unsigned *dst = &bss_start; dst < &bss_end;) *dst++ = 0;
    // Keep Nordic SoftDevice interrupt levels free. PendSV always runs last.
    *(volatile unsigned char *)0xe000ed22u = 7 << 5;
    *(volatile unsigned char *)0xe000ed23u = 6 << 5;
    *(volatile unsigned char *)(0xe000e400u + RX_IRQ) = 6 << 5;
#ifdef XIAO
    *(volatile unsigned char *)(0xe000e400u + 9) = 6 << 5;
#endif
    board_init();
#ifndef XIAO
    SYST_RVR = CLOCK_HZ / 1000 - 1;
    SYST_CVR = 0;
    SYST_CSR = 7; // processor clock, interrupt, enable
#endif
    tasks_start();
}

// A single producer (UART IRQ) and a single consumer (shell). On overrun
// discard the partial line instead of executing a truncated command.
static volatile unsigned char rx[256], head, tail;
static volatile int dropped;

void rx_push(int byte) {
    unsigned char next = head + 1;
    if (byte < 0 || next == tail) {
        dropped = 1;
        return;
    }
    rx[head] = byte;
    head = next;
}

void shell_delay(unsigned ms) {
    unsigned start = milliseconds();
    do {
        task_sleep(1);
        user_service();
#ifdef XIAO
        usb_service();
        ble_service();
#else
        lan_service();
#endif
    } while (milliseconds() - start < ms);
}

int board_read(void) {
    user_service();
#ifdef XIAO
    ble_service();
    int usb = usb_read();
    if (usb != -1) return usb;
#else
    lan_service();
#endif
    unsigned key = app_lock();
    int byte = -1;
    if (dropped) {
        dropped = 0;
        tail = head;
        byte = -2;
    } else if (head != tail) {
        byte = rx[tail++];
    }
    app_unlock(key);
    return byte;
}

void idle(void) {
    // Only the idle thread runs here. The board timer wakes us every ms.
    __asm__ volatile("dsb\nwfi" ::: "memory");
}

void uart_write(unsigned char byte) {
    if (byte == '\n') board_write('\r');
    board_write(byte);
}

// Freestanding support for the compiler's stack checks and InlineArray zeros.
const unsigned __stack_chk_guard = 0xa56fa900;
void __stack_chk_fail(void) { power_off(); }

void __aeabi_memclr(void *buffer, unsigned count) {
    unsigned char *p = buffer;
    while (count--) *p++ = 0;
}
void __aeabi_memclr4(void *, unsigned) __attribute__((alias("__aeabi_memclr")));

void __aeabi_memcpy(void *dst, const void *src, unsigned count) {
    unsigned char *d = dst;
    const unsigned char *s = src;
    while (count--) *d++ = *s++;
}
void __aeabi_memcpy4(void *, const void *, unsigned) __attribute__((alias("__aeabi_memcpy")));
void __aeabi_memcpy8(void *, const void *, unsigned) __attribute__((alias("__aeabi_memcpy")));
