#include "platform.h"
#include "process.h"
#include "native.h"

#define ICSR (*(volatile unsigned *)0xe000ed04u)
#define GUARD 0x51acced0u

extern void swift_main(void);
extern unsigned swift_pick(unsigned ready, unsigned cursor);
extern void swift_worker(unsigned kind, unsigned interval);

struct thread {
    unsigned *sp, *bottom;
    unsigned deadline, interval, blocked;
    TaskInfo info;
};
static struct thread threads[TASK_SLOTS];
static struct thread *current;
static struct thread *volatile program;
unsigned thread_control; // PendSV epilogue consumes this with the incoming PSP
static unsigned cursor, next_pid = 3;
// The shell also runs the filesystem and peripheral commands.
#ifdef WITH_NATIVE
static _Alignas(8) unsigned shell_stack[4096];
#else
static _Alignas(8) unsigned shell_stack[6144];
#endif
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
    unsigned *sp = base + (index == 1 ? sizeof shell_stack / sizeof *shell_stack : 768) - 16;
    if (kind == TASK_USER) {
        base = (unsigned *)USER_STACK_LOW;
        sp = (unsigned *)USER_STACK_TOP - 16;
#ifdef WITH_NATIVE
    } else if (kind == TASK_BSD) {
        base = (unsigned *)N_LOW(interval);
        sp = (unsigned *)(N_TOP(interval) - N_START) - 16;
#endif
    } else {
        *base = GUARD;
    }
    for (unsigned i = 0; i < 16; ++i) sp[i] = 0;
    // A user executable owns its startup stub and must exit through SVC.
    sp[13] = kind == TASK_USER ? 0 : (unsigned)power_off;
    sp[14] = (kind == TASK_USER ? interval : (unsigned)run) & ~1u;
#ifdef WITH_NATIVE
    if (kind == TASK_BSD) native_prepare(interval, sp+8);
#endif
    sp[15] = 1u << 24; // Thumb state
    t->sp = sp;
    t->bottom = base;
    t->interval = interval;
    t->blocked = 0;
    if (kind == TASK_USER) program = t;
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
unsigned *select_stack(unsigned *frame, const unsigned *regs) {
    if (current && current->info.kind) {
        if (current == program) {
            unsigned p = (unsigned)frame;
            if ((p & 7) || p < USER_STACK_LOW + 32 || p > USER_STACK_TOP - 32)
                task_exit_user(USER_FAULT, 0);
#ifdef WITH_NATIVE
        } else if (current->info.kind == TASK_BSD) {
            unsigned p = (unsigned)frame, i = current->interval;
            if ((p & 7) || p < N_LOW(i) + 32 || p > N_TOP(i) - 32)
                task_exit_user(USER_FAULT, 0);
#endif
        } else if (frame <= current->bottom + 8 || *current->bottom != GUARD) {
            power_off();
        }
        if (current->info.kind) {
            current->sp = frame - 8;
            for (unsigned i = 0; i < 8; ++i) current->sp[i] = regs[i];
        }
    }
    unsigned now = milliseconds(), ready = 0;
    for (unsigned i = 1; i < TASK_SLOTS; ++i) {
        struct thread *t = threads + i;
        if (!t->info.kind || t->blocked) continue;
        if (t->info.sleeping && (int)(now - t->deadline) >= 0) t->info.sleeping = 0;
        if (!t->info.sleeping) ready |= 1u << i;
    }
    unsigned slot = ready ? swift_pick(ready, cursor) : 0;
    if (slot >= TASK_SLOTS || !threads[slot].info.kind) power_off();
    if (slot >= 3) cursor = slot;
    current = threads + slot;
#ifdef WITH_NATIVE
    // Map the private address ranges of the incoming unprivileged task.
    unsigned native = native_current();
    unsigned mapping = current == program ? 1 : native ? 1 + native : 0;
    user_map(mapping);
    thread_control = mapping ? 3u : 2u;
#else
    thread_control = current == program ? 3u : 2u; // PSP, nPRIV only for user
#endif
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
    if (threads[slot].blocked) snapshot.sleeping = 1;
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

unsigned user_pid(void) {
    unsigned key = app_lock();
    unsigned pid = program ? program->info.pid : 0;
    app_unlock(key);
    return pid;
}

unsigned task_current_user(void) {
    return current && (current == program || current->info.kind == TASK_BSD)
               ? current->info.pid : 0;
}

void task_suspend_user(void) {
    current->blocked = 1;
    threads[1].info.sleeping = 0;
    task_request_switch();
}

void task_resume_user(void) {
    if (program) program->blocked = 0;
}

#ifdef WITH_NATIVE
unsigned native_current(void) {
    return current && current->info.kind == TASK_BSD ? current->interval + 1 : 0;
}

void native_resume(unsigned pid) {
    for (unsigned i = 3; i < TASK_SLOTS; ++i)
        if (threads[i].info.kind == TASK_BSD && threads[i].info.pid == pid)
            threads[i].blocked = 0;
}

static void stop_native(struct thread *t, unsigned reason, int result) {
    t->info.kind = 0;
    native_stopped(t->interval, reason, result);
    threads[1].info.sleeping = 0;
    if (t == current) task_request_switch();
}
#endif

void task_exit_user(unsigned reason, int result) {
#ifdef WITH_NATIVE
    if (native_current()) {
        stop_native(current, reason, result);
        return;
    }
#endif
    struct thread *t = program;
    if (!t) return;
    program = 0;
    t->info.kind = 0;
    user_stopped(t->info.pid, reason, result);
    if (t == current) {
        threads[1].info.sleeping = 0;
        task_request_switch();
    }
}

int task_kill(unsigned pid) {
    unsigned key = app_lock();
    for (unsigned i = 3; i < TASK_SLOTS; ++i) {
        TaskInfo *info = &threads[i].info;
        if (info->kind && info->pid == pid) {
            if (info->kind == TASK_BLINK) board_aux_led(0);
            if (info->kind == TASK_USER) task_exit_user(USER_KILLED, 0);
#ifdef WITH_NATIVE
            else if (info->kind == TASK_BSD) stop_native(threads+i, USER_KILLED, 0);
#endif
            else info->kind = 0;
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
