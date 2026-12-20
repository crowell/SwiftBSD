#include "platform.h"

#define ICSR (*(volatile unsigned *)0xe000ed04u)
#define GUARD 0x51acced0u

extern void swift_main(void);
extern unsigned swift_pick(unsigned ready, unsigned cursor);
extern void swift_worker(unsigned kind, unsigned interval);

struct thread {
    unsigned *sp, *bottom;
    unsigned deadline, interval;
    TaskInfo info;
};
static struct thread threads[TASK_SLOTS];
static struct thread *current;
static unsigned cursor, next_pid = 3;
// The shell also runs the filesystem and peripheral commands.
static _Alignas(8) unsigned shell_stack[6144];
static _Alignas(8) unsigned small_stacks[TASK_SLOTS - 1][768];

void task_request_switch(void) {
    ICSR = 1u << 28;
    __asm__ volatile("dsb\nisb" ::: "memory");
}

static void run(void) {
    switch (current->info.kind) {
    case TASK_IDLE:
        for (;;) idle();
    case TASK_SHELL:
        swift_main();
        power_off();
    case TASK_HEARTBEAT:
        for (;;) {
            heartbeat_service();
            task_sleep(10);
        }
    default:
        swift_worker(current->info.kind, current->interval);
        unsigned key = app_lock();
        current->info.kind = 0;
        task_request_switch();
        app_unlock(key);
        for (;;) {} // a completed task is never dispatched again
    }
}

static void prepare(unsigned index, unsigned pid, unsigned kind, unsigned interval) {
    struct thread *t = threads + index;
    unsigned *base = index == 1 ? shell_stack : small_stacks[index ? index - 1 : 0];
    unsigned *sp = base + (index == 1 ? 6144 : 768) - 16;
    *base = GUARD;
    for (unsigned i = 0; i < 16; ++i) sp[i] = 0;
    sp[13] = (unsigned)power_off;
    sp[14] = (unsigned)run & ~1u;
    sp[15] = 1u << 24; // Thumb state
    t->sp = sp;
    t->bottom = base;
    t->interval = interval;
    t->info = (TaskInfo){.pid = pid, .kind = kind};
}

void tasks_start(void) {
    prepare(0, 0, TASK_IDLE, 0);
    prepare(1, 1, TASK_SHELL, 0);
    prepare(2, 2, TASK_HEARTBEAT, 0);
    __asm__ volatile("msr psp, %0" :: "r"(0u) : "memory");
    task_request_switch();
    __asm__ volatile("cpsie i\nisb" ::: "memory");
    for (;;) {}
}

// Only PendSV schedules. A timer interrupt can request another reschedule
// while we are here, but cannot mutate task state or preempt another PendSV.
unsigned *select_stack(unsigned *saved) {
    if (current) {
        if (saved <= current->bottom || *current->bottom != GUARD) power_off();
        current->sp = saved;
    }
    unsigned now = milliseconds(), ready = 0;
    for (unsigned i = 1; i < TASK_SLOTS; ++i) {
        struct thread *t = threads + i;
        if (!t->info.kind) continue;
        if (t->info.sleeping && (int)(now - t->deadline) >= 0) t->info.sleeping = 0;
        if (!t->info.sleeping) ready |= 1u << i;
    }
    unsigned slot = ready ? swift_pick(ready, cursor) : 0;
    if (slot >= TASK_SLOTS || !threads[slot].info.kind) power_off();
    if (slot >= 3) cursor = slot;
    current = threads + slot;
    current->info.runs++;
    return current->sp;
}

void task_sleep(unsigned ms) {
    unsigned key = app_lock();
    current->deadline = milliseconds() + ms;
    current->info.sleeping = 1;
    task_request_switch();
    app_unlock(key);
}

void task_work(void) { current->info.work++; }

TaskInfo task_info(unsigned slot) {
    unsigned key = app_lock();
    TaskInfo snapshot = threads[slot].info;
    app_unlock(key);
    return snapshot;
}

unsigned task_spawn(unsigned kind, unsigned interval) {
    unsigned key = app_lock(), pid = 0;
    for (unsigned i = 3; i < TASK_SLOTS; ++i) {
        if (threads[i].info.kind) continue;
        // Skip active PIDs even after unsigned wrap.
        for (;;) {
            pid = next_pid++;
            if (next_pid < 3) next_pid = 3;
            unsigned j = 3;
            while (j < TASK_SLOTS && (!threads[j].info.kind || threads[j].info.pid != pid)) ++j;
            if (j == TASK_SLOTS) break;
        }
        prepare(i, pid, kind, interval);
        break;
    }
    app_unlock(key);
    return pid;
}

int task_kill(unsigned pid) {
    unsigned key = app_lock();
    for (unsigned i = 3; i < TASK_SLOTS; ++i) {
        TaskInfo *info = &threads[i].info;
        if (info->kind && info->pid == pid) {
            if (info->kind == TASK_BLINK) board_aux_led(0);
            info->kind = 0;
            app_unlock(key);
            return 1;
        }
    }
    app_unlock(key);
    return 0;
}

// Blink state belongs to the heartbeat and shell. Keep the pin and its
// reported state synchronized, including when the shell changes mode.
static unsigned blinking = 1, lit = 1, last;

unsigned led_mode(int mode) {
    unsigned key = app_lock();
    if (mode >= 0) {
        blinking = mode == 2;
        lit = mode != 0;
        board_led(lit);
        last = milliseconds();
    }
    unsigned result = (blinking << 1) | lit;
    app_unlock(key);
    return result;
}

void heartbeat_service(void) {
    unsigned key = app_lock();
    if (blinking && milliseconds() - last >= 500) {
        last = milliseconds();
        lit ^= 1;
        board_led(lit);
        task_work();
    }
    app_unlock(key);
}
