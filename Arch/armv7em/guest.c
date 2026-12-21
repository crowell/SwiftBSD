// Run a family of unmodified 2.11BSD user programs. Each instruction quantum
// yields to the other guests and services native USB/network I/O. No guest
// may issue raw host syscalls or execute data on the Cortex-M4.
#include "guest.h"
#include "platform.h"
#include "process.h"
#include "upload.h"
#include "flashfs.h"

void guest_put(const char *s) { while (*s) uart_write(*s++); }
void guest_decimal(unsigned v) {
    if (v >= 10) guest_decimal(v / 10);
    uart_write((unsigned char)('0' + v % 10));
}
int guest_equal(const char *s, const char *t) {
    while (*s && *s == *t) { ++s; ++t; }
    return *s == *t;
}
static int starts(const char *s, const char *t) {
    while (*t) if (*s++ != *t++) return 0;
    return 1;
}
const struct pdp_image *guest_find(const char *name) {
    if (starts(name, "/bin/")) name += 5;
    else if (starts(name, "/usr/bin/") || starts(name, "/usr/ucb/")) name += 9;
    for (const struct pdp_image *im = pdp_images; im->name; ++im)
        if (guest_equal(name, im->name)) return im;
    return 0;
}

void guest_exit(struct process *p, unsigned status) {
    struct process *saved = cur;
    cur = p;
    for (unsigned i = 0; i < FDS; ++i) guest_io_close(p, i);
    guest_drop_memory();
    p->status = status;
    p->state = ZOMBIE;
    for (unsigned i = 0; i < PROCS; ++i) {
        struct process *other = bsd->proc+i;
        if (other->pid == p->parent) other->signals |= 1u << 19; // SIGCHLD
        if (other->parent == p->pid) other->parent = 1;
    }
    cur = saved;
}

static unsigned next_pid(void) {
    // Wait arguments and successful syscall results use signed 16-bit PIDs.
    for (;;) {
        if (++bsd->pid > 32767) bsd->pid = 2;
        unsigned i = 0;
        while (i < PROCS &&
               (!bsd->proc[i].state || bsd->proc[i].pid != bsd->pid)) ++i;
        if (i == PROCS) return bsd->pid;
    }
}

static int fork_guest(void) {
    // The PDP-11 fork stub skips the child's CLR R0 in the parent.
    for (unsigned i = 1; i < PROCS; ++i) {
        struct process *p = bsd->proc + i;
        if (p->state != UNUSED) continue;
        *p = *cur;
        guest_fork_memory();
        for (unsigned j = 0; j < FDS; ++j)
            if (p->fd[j]) ++bsd->objects[p->fd[j]-1].refs;
        ++bsd->forks;
        p->parent = cur->pid;
        p->pid = next_pid();
        p->r[0] = 0;
        p->r[8] &= ~1;
        p->pending = p->calls = p->signals = 0;
        return (int)p->pid;
    }
    return -M_EAGAIN;
}

static int wait_child(int pid, unsigned status, unsigned flags, int legacy) {
    int found = 0;
    for (unsigned i = 1; i < PROCS; ++i) {
        struct process *p = bsd->proc + i;
        if (p->state == UNUSED || p->parent != cur->pid || (pid > 0 && (unsigned)pid != p->pid))
            continue;
        found = 1;
        if (p->state != ZOMBIE) continue;
        if (legacy) cur->r[1] = (word)p->status;
        else if (status) pdp_store(status, p->status, 1);
        p->state = UNUSED;
        return (int)p->pid;
    }
    return !found ? -10 : (flags & 1) ? 0 : WAIT_IO;
}

static int vector(struct args *args, unsigned addr) {
    if (!addr) return 0;
    for (; addr < 65535; addr += 2) {
        unsigned s = pdp_load(addr, 1);
        if (!s) return 0;
        if (args->n == ARGS) return -7; // E2BIG
        args->offsets[args->n++] = (word)args->used;
        do {
            if (args->used == STRINGS) return -7;
            if (s > 65535) return -M_EFAULT;
            args->data[args->used++] = (char)pdp_load(s++, 0);
        } while (args->data[args->used-1]);
    }
    return -M_EFAULT;
}

static int exec_guest(unsigned path, unsigned argv, unsigned env) {
    char name[64];
    int rc = guest_string(name, sizeof name, path);
    if (rc < 0) return rc;
    const struct pdp_image *im = guest_find(name);
    if (!im) return -M_ENOENT;
    struct args args = {0};
    if ((rc = vector(&args, argv)) < 0) return rc;
    args.argc = args.n;
    if ((rc = vector(&args, env)) < 0) return rc;
    if (bsd->debug) { guest_put("exec "); guest_put(name); uart_write('\n'); }
    return guest_exec(im, &args);
}

static void put32(unsigned addr, unsigned value) {
    pdp_store(addr, value >> 16, 1);
    pdp_store(addr+2, value, 1);
}

static int kill_guest(unsigned pid, unsigned sig) {
    if (sig > 31) return -M_EINVAL;
    for (unsigned i = 0; i < PROCS; ++i) {
        struct process *p = bsd->proc + i;
        if (p->state != RUNNING || p->pid != pid) continue;
        if (sig) p->signals |= 1u << (sig-1);
        return 0;
    }
    return -M_ESRCH;
}

int guest_trap(unsigned code) {
    // 2.11BSD passes 16-bit words after the return address at (SP).
    unsigned sp = cur->r[6] + 2;
    if (!code) { code = pdp_load(sp, 1); sp += 2; }
    unsigned a = pdp_load((word)sp, 1), b = pdp_load((word)(sp+2), 1);
    unsigned c = pdp_load((word)(sp+4), 1), d = pdp_load((word)(sp+6), 1);
    if (bsd->debug && !cur->pending) {
        guest_decimal(cur->pid); guest_put(" sys "); guest_decimal(code);
        uart_write(' '); guest_decimal(a); uart_write(' '); guest_decimal(b);
        uart_write(' '); guest_decimal(c); uart_write('\n');
    }
    switch (code) {
    case 1: guest_exit(cur, (a & 255) << 8); return 0;
    case 2: case 66: {
        int pid = fork_guest();
        cur->r[7] += 2;
        return pid;
    }
    case 7: return wait_child((int16_t)a, b, c, 0);
    case 11: case 59: return exec_guest(a, b, code == 11 ? 0 : c);
    case 20: return (int)cur->pid;
    case 24: case 25: case 47: case 48: return 0;
    case 27: return (int)cur->parent;
    case 31: return guest_sigaction(a, b, c, d);
    case 32: {
        unsigned previous = cur->mask;
        if (b) {
            unsigned mask = pdp_load(b, 1) << 16 | pdp_load(b+2, 1);
            if (!a || a > 3) return -M_EINVAL;
            cur->mask = (a == 1 ? previous | mask : a == 2 ? previous & ~mask : mask)
                      & ~((1u << 8) | (1u << 16));
        }
        if (c) put32(c, previous);
        return 0;
    }
    case 35: // sigaltstack query. We support the normal user stack only.
        if (a) return -M_ENOSYS;
        if (b) { put32(b, 0); pdp_store(b+4, 4, 1); }
        return 0;
    case 37: return kill_guest(a, b);
    case 60: return 022;
    case 64: return PAGE;
    case 69:
        if (a >= cur->r[6]) return -M_ENOMEM;
        cur->brk = a;
        return 0;
    case 81: return 1;
    case 84: return wait_child(-1, 0, 0, 1);
    case 89: return FDS;
    case 103: return guest_sigreturn(a);
    case 116: {
        unsigned now = milliseconds();
        if (a) { put32(a, now / 1000); put32(a+4, (now % 1000)*1000); }
        if (b) put32(b, 0);
        return 0;
    }
    default: return guest_io(code, a, b, c, d);
    }
}

static struct { unsigned exit_code, peak, forks, copies, execs, calls; } stats;

// Canonical line editing belongs to the foreground guest terminal. Ctrl-C
// or reopening USB always gives the native shell back to its operator.
static int console(void) {
    int c = board_read();
    if (c == -3 || c == 3 || c == -2) return -1;
    // Keep reading even when a command has stopped consuming stdin. A
    // pending line must never prevent Ctrl-C or disconnect from taking effect.
    if (c >= 0) {
        if (bsd->head - bsd->tail == sizeof bsd->ahead) return -1;
        bsd->ahead[bsd->head++ % sizeof bsd->ahead] = (byte)c;
    }
    if (bsd->pos < bsd->available || bsd->eof || bsd->head == bsd->tail) return 0;
    c = bsd->ahead[bsd->tail++ % sizeof bsd->ahead];
    if (c == 10 && bsd->skip_lf) { bsd->skip_lf = 0; return 0; }
    bsd->skip_lf = c == 13;
    if (c == 8 || c == 127) {
        if (bsd->typed) { --bsd->typed; guest_put("\b \b"); }
    } else if (c == 21) {
        while (bsd->typed) { --bsd->typed; guest_put("\b \b"); }
    } else if (c == 4 || c == 10 || c == 13) {
        if (c != 4) {
            uart_write('\n');
            bsd->line[bsd->typed++] = '\n';
        } else if (!bsd->typed) bsd->eof = 1;
        bsd->pos = 0;
        bsd->available = bsd->typed;
        bsd->typed = 0;
    } else if (c == 9 || (c >= 32 && c <= 126)) {
        if (bsd->typed == sizeof bsd->line - 1) return -1;
        bsd->line[bsd->typed++] = (byte)c;
        uart_write((byte)c);
    }
    return 1;
}

static void schedule(int startup) {
    unsigned start = milliseconds();
    while (bsd->proc[0].state == RUNNING) {
        if (startup && milliseconds() - start >= 5000) {
            guest_put("bsd: startup timeout\n");
            guest_exit(&bsd->proc[0], 15);
            break;
        }
        unsigned progress = 0;
        for (unsigned i = 0; i < PROCS; ++i) {
            cur = bsd->proc+i;
            if (cur->state != RUNNING) continue;
            bsd->fault = 0;
            guest_signal();
            if (cur->state != RUNNING) { progress = 1; continue; }
            unsigned step = cur->pending;
            if (!step) {
                step = pdp_run(cur->r, 256);
                progress = 1;
                if (!step) continue;
                ++cur->calls;
                ++bsd->trap;
            }
            if ((step >> 16) == 1) {
                int rc = guest_trap(step & 255);
                if (!bsd->fault && rc == RESTORED) { cur->pending = 0; continue; }
                if (rc == -32) cur->signals |= 1u << 12; // SIGPIPE
                if (!bsd->fault && rc == WAIT_IO) { cur->pending = step; continue; }
                progress = 1;
                cur->pending = 0;
                if (bsd->debug) {
                    guest_put(" -> ");
                    if (rc < 0) uart_write('-');
                    guest_decimal(rc < 0 ? 0u-(unsigned)rc : (unsigned)rc);
                    uart_write('\n');
                }
                if (!bsd->fault) {
                    cur->r[0] = (word)(rc < 0 ? -rc : rc);
                    cur->r[8] = (cur->r[8] & ~1u) | (rc < 0);
                    continue;
                }
            }
            guest_put("bsd: "); guest_put(cur->image->name);
            if (bsd->fault == M_ENOMEM) guest_put(" out of pages");
            else if (bsd->fault) guest_put(" address fault");
            else { guest_put(" unsupported instruction "); guest_decimal(step & 65535); }
            guest_put(" pc "); guest_decimal(cur->r[7]); uart_write('\n');
            guest_exit(cur, bsd->fault ? 11 : 4);
        }
        if (bsd->proc[0].state != RUNNING) break;
        int input = console();
        if (input < 0) { guest_put("^C\n"); guest_exit(&bsd->proc[0], 2); break; }
        if (!progress && !input) task_sleep(1);
    }
}

static int parse_args(struct args *args, const char *s) {
    if (!*s) {
        guest_arg(args, "sh");
        guest_arg(args, "-i");
    } else if (starts(s, "-c ") || starts(s, "sh -c ")) {
        guest_arg(args, "sh");
        guest_arg(args, "-c");
        guest_arg(args, s + (*s == '-' ? 3 : 6));
    } else {
        while (*s) {
            char wordbuf[97];
            unsigned n = 0;
            while (*s && *s != ' ') wordbuf[n++] = *s++;
            wordbuf[n] = 0;
            if (guest_arg(args, wordbuf)) return -1;
            while (*s == ' ') ++s;
        }
    }
    args->argc = args->n;
    return guest_arg(args, "PATH=/bin:/usr/bin:/usr/ucb") || guest_arg(args, "HOME=/") ||
           guest_arg(args, "TERM=dumb") || guest_arg(args, "PS1=bsd# ");
}

static void session_run(const char *s, int trace, int startup) {
    struct args args = {0};
    if (parse_args(&args, s)) { guest_put("bsd: too many arguments\n"); return; }
    const struct pdp_image *im = guest_find(args.data);
    if (!im) { guest_put("bsd: no such program (bsd list)\n"); return; }
    struct session session = {0};
    bsd = &session;
    cur = bsd->proc;
    cur->state = RUNNING;
    bsd->pid = cur->pid = 1;
    bsd->debug = trace;
    guest_io_init();
    if (guest_exec(im, &args)) {
        guest_put("bsd: bad executable\n");
        guest_exit(cur, 126 << 8);
    } else schedule(startup);
    for (unsigned i = 1; i < PROCS; ++i)
        if (bsd->proc[i].state == RUNNING) guest_exit(bsd->proc+i, 15);
    unsigned status = bsd->proc[0].status;
    stats.exit_code = status & 127 ? 128+(status & 127) : status >> 8;
    stats.peak = bsd->peak;
    stats.forks = bsd->forks;
    stats.copies = bsd->copies;
    stats.execs = bsd->execs;
    stats.calls = bsd->trap;
    if (stats.exit_code) {
        guest_put("bsd: exit "); guest_decimal(stats.exit_code); uart_write('\n');
    }
    cur = 0;
    bsd = 0;
}

// A distinctive, explicitly installed script opts into running at boot.
// Never create or repair a volume here. A missing or unreadable file is fine.
void pdp_startup(void) {
    static const char marker[] = ": SwiftBSD-M startup\n";
    unsigned char header[sizeof marker - 1];
    int size = fs_size("swiftbsd.rc");
    if (size < (int)sizeof header || size > 2048 ||
        fs_read("swiftbsd.rc", 0, header, sizeof header) != (int)sizeof header) return;
    for (unsigned i = 0; i < sizeof header; ++i)
        if (header[i] != (byte)marker[i]) return;
    session_run("sh /flash/swiftbsd.rc", 0, 1);
}

int pdp_command(const char *cmd, const char *args) {
    if (!guest_equal(cmd, "bsd")) return 0;
    if (guest_equal(args, "list")) {
        guest_put("2.11BSD PDP-11:");
        for (const struct pdp_image *im = pdp_images; im->name; ++im) {
            uart_write(' '); guest_put(im->name);
        }
        uart_write('\n');
    } else if (guest_equal(args, "stats")) {
        guest_put("exit "); guest_decimal(stats.exit_code);
        guest_put(" exec "); guest_decimal(stats.execs);
        guest_put(" fork "); guest_decimal(stats.forks);
        guest_put(" cow "); guest_decimal(stats.copies);
        guest_put(" traps "); guest_decimal(stats.calls);
        guest_put(" peak pages "); guest_decimal(stats.peak);
        uart_write('/'); guest_decimal(NPAGES); uart_write('\n');
    } else if (upload_active()) guest_put("bsd: upload in progress\n");
    else if (!guest_console_free()) guest_put("bsd: stop user job first\n");
    else {
        int trace = starts(args, "-x ");
        session_run(args + (trace ? 3 : 0), trace, 0);
    }
    return 1;
}
