// SwiftBSD-M. PendSV calls the Swift selector. The UART ISR only queues bytes.
#pragma once

void uart_write(unsigned char byte);
int board_read(void);
int device_command(const unsigned char *bytes, unsigned length);
void shell_delay(unsigned ms);
void upload_cancel(void);
void usb_service(void);
void lan_init(void);
void lan_service(void);
unsigned int milliseconds(void);
void idle(void);
void board_led(int on);
void reboot(void) __attribute__((noreturn));
void power_off(void) __attribute__((noreturn));

void board_init(void);
void board_write(unsigned char byte);
void board_rx_irq(void);
void board_timer_irq(void);
void clock_tick(void);
void rx_push(int byte);

int usb_read(void);
void usb_write(unsigned char byte);
void usb_finish(void);
void usb_flush(void);

// The thread stacks and hardware register frames stay in the architecture layer.
enum { TASK_SLOTS = 8, TASK_IDLE, TASK_SHELL, TASK_HEARTBEAT, TASK_SPIN,
       TASK_COUNT, TASK_SLEEP, TASK_BLINK, TASK_USER, TASK_BSD };
typedef struct {
    unsigned pid, kind, sleeping, runs, work;
} TaskInfo;
void tasks_start(void) __attribute__((noreturn));
void task_switch(void);
void task_request_switch(void);
void task_sleep(unsigned ms);
void task_work(void);
TaskInfo task_info(unsigned slot);
unsigned task_spawn(unsigned kind, unsigned interval);
int task_kill(unsigned pid);
void board_aux_led(int on);
unsigned led_mode(int mode);
void heartbeat_service(void);

#if defined(__arm__) && !defined(__swift__)
// Mask just the two application interrupts and PendSV, never the radio.
static inline unsigned app_lock(void) {
    unsigned previous;
    __asm__ volatile("mrs %0, basepri\nmsr basepri_max, %1\nisb"
                     : "=&r"(previous) : "r"(0xc0u) : "memory");
    return previous;
}
static inline void app_unlock(unsigned previous) {
    __asm__ volatile("msr basepri, %0\nisb" :: "r"(previous) : "memory");
}
#endif
#include "pdp.h"

#ifdef WITH_NATIVE
int native_command(const unsigned char *bytes, unsigned length);
#endif
