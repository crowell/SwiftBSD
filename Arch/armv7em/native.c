// Foreground native processes use the same PendSV, SVC and USB service loop
// as the Swift programs. Each stage sees just its private data and stack.
#include "native.h"
#include "platform.h"
#include "process.h"
#include "mabi.h"
#include "upload.h"
#include "vfs.h"
#ifdef XIAO
#include "s140.h"
#endif

static const char *const names[] = {
#define CMD(name) #name,
#include "../../Userland/SwiftBSD-M/bsd/commands.def"
#undef CMD
    "rescue"
};
#define COUNT (sizeof names / sizeof names[0])
const char *native_name(unsigned i) { return i < COUNT ? names[i] : 0; }

enum { CLOSED, CONSOLE, PIPE, FILE_HANDLE, WAIT = -1000, CAPACITY = 512 };
struct file { unsigned kind, value; };
struct process {
    unsigned pid;
    volatile unsigned done, reason;
    volatile int code;
    unsigned *volatile request;
    struct file fd[M_FD_MAX];
};
struct pipe { unsigned head, tail; unsigned char data[CAPACITY]; };
struct group {
    struct native_plan plan;
    struct process child[N_STAGES];
    struct pipe pipe[N_STAGES-1];
    unsigned char line[CAPACITY];
    unsigned typed, ready, pos, eof, cr;
};
static struct group *group; // Owned by the foreground shell until the last exit.
static struct { unsigned count, pid, ms, calls; int code; } stats;
static void put(const char *s) { while (*s) uart_write(*s++); }
static void number(unsigned v) {
    if (v >= 10) number(v / 10);
    uart_write('0' + v % 10);
}
static int same(const char *s, const char *t) {
    while (*s && *s == *t) { ++s; ++t; }
    return *s == *t;
}
static int starts(const char *s, const char *t) {
    while (*t) if (*s++ != *t++) return 0;
    return 1;
}
static const char *applet(const char *s) {
    if (starts(s, "/rescue/")) s += 8;
    for (unsigned i = 0; i < COUNT; ++i)
        if (same(names[i], s)) return names[i];
    return 0;
}

void native_prepare(unsigned i, unsigned *frame) {
    const struct native_stage *stage = &group->plan.stage[i];
    // The top 256 bytes hold argv pointers and the original bounded strings.
    _Static_assert((N_ARGS + 1)*sizeof(char *) + N_LINE+1 <= 256, "argv too large");
    char **argv = (char **)(N_TOP(i) - 256);
    char *out = (char *)(argv + stage->argc + 1);
    for (unsigned j = 0; j < stage->argc; ++j) {
        const char *arg = stage->argv[j];
        argv[j] = out;
        do *out++ = *arg; while (*arg++);
    }
    argv[stage->argc] = 0;
    frame[-3] = N_DATA(i); // r9 static base for Clang -frwpi, saved in PendSV
    frame[0] = stage->argc;
    frame[1] = (unsigned)argv;
    frame[5] = 0;
    frame[6] = N_ENTRY;
}

void native_stopped(unsigned i, unsigned reason, int code) {
    struct process *p = group->child+i;
    p->request = 0;
    p->reason = reason;
    p->code = code;
    p->done = 1;
}

static int inside(unsigned a, unsigned n, unsigned lo, unsigned hi) {
    return a >= lo && a <= hi && n <= hi-a;
}

static int valid(unsigned i, const unsigned *f, unsigned a, unsigned n, int write) {
    unsigned sp = (unsigned)(f+8) + (f[7] & 512u ? 4 : 0);
    return inside(a, n, sp, N_TOP(i)) ||
           inside(a, n, N_DATA(i), N_DATA(i)+4096) ||
           (!write && inside(a, n, N_ROM, N_ROM+(unsigned)native_file_size));
}

// Called only for unprivileged Thread mode on PSP. Validate the complete
// request here and leave the caller blocked while the console performs I/O.
void native_svc(unsigned i, unsigned *f) {
    if (((unsigned)f & 7) || !inside((unsigned)f, 32, N_LOW(i)+32, N_TOP(i)) ||
        !inside(f[6]-2, 2, N_ENTRY, N_ROM+(unsigned)native_file_size) ||
        (f[6] & 1) || *(const unsigned short *)(f[6]-2) != 0xdf01) {
        task_exit_user(USER_FAULT, 0);
        return;
    }
    ++stats.calls;
    task_work();
    switch (f[0]) {
    case M_SYS_EXIT: task_exit_user(USER_EXIT, (int)f[1]); return;
    case M_SYS_GETPID: f[0] = task_current_user(); return;
    case M_SYS_UPTIME: f[0] = milliseconds(); return;
    case M_SYS_READ: case M_SYS_WRITE:
        if (f[3] > M_IO_MAX) { f[0] = -M_EINVAL; return; }
        if (f[3] && !valid(i, f, f[2], f[3], f[0] == M_SYS_READ)) goto fault;
        break;
    case M_SYS_DIR: case M_SYS_OPEN: case M_SYS_UNLINK: {
        unsigned n = f[0] == M_SYS_OPEN ? f[3] : f[0] == M_SYS_DIR ? f[2] & 65535 : f[2];
        if (!n || n > M_PATH_MAX) { f[0] = -M_EINVAL; return; }
        if (!valid(i, f, f[1], n, 0) ||
            (f[0] == M_SYS_DIR && !valid(i, f, f[3], M_PATH_MAX+1, 1))) goto fault;
        break;
    }
    case M_SYS_CLOSE: break;
    default: f[0] = -M_ENOSYS; return;
    }
    group->child[i].request = f;
    task_suspend_user();
    return;
fault:
    f[0] = -M_EFAULT;
}

static int close_fd(struct file *s) {
    if (s->kind == CLOSED) return -M_EBADF;
    int rc = s->kind == FILE_HANDLE ? vfs_close(s->value) : 0;
    s->kind = CLOSED;
    return rc;
}

static int open_fd(struct file *s, const char *path, unsigned flags) {
    int v = vfs_open(path, flags);
    if (v < 0) return v;
    *s = (struct file){FILE_HANDLE, (unsigned)v};
    return 0;
}

static int path_io(struct process *p, const unsigned *f) {
    char path[M_PATH_MAX + 1];
    const char *src = (const char *)f[1];
    unsigned n = f[0] == M_SYS_OPEN ? f[3] : f[2] & 65535;
    for (unsigned j = 0; j < n; ++j) {
        if (!src[j]) return -M_EINVAL;
        path[j] = src[j];
    }
    path[n] = 0;
    if (f[0] == M_SYS_DIR) return vfs_dir(path, f[2] >> 16, (char *)f[3]);
    if (f[0] == M_SYS_UNLINK) return vfs_remove_tmp(path);
    for (unsigned fd = 3; fd < M_FD_MAX; ++fd) {
        if (p->fd[fd].kind) continue;
        int rc = open_fd(&p->fd[fd], path, f[2]);
        return rc ? rc : (int)fd;
    }
    return -M_EMFILE;
}

static int transfer(unsigned i, unsigned *f) {
    struct process *p = group->child+i;
    if (f[0] == M_SYS_OPEN || f[0] == M_SYS_UNLINK || f[0] == M_SYS_DIR)
        return path_io(p, f);
    unsigned fd = f[1], n = f[3];
    if (fd >= M_FD_MAX) return -M_EBADF;
    struct file *s = p->fd+fd;
    if (f[0] == M_SYS_CLOSE) return close_fd(s);
    int write = f[0] == M_SYS_WRITE;
    unsigned char *buf = (unsigned char *)f[2];
    if (s->kind == CLOSED || (fd <= 2 && write != (fd != 0))) return -M_EBADF;
    if (!n) return 0;
    if (s->kind == FILE_HANDLE)
        return write ? vfs_write(s->value, buf, n) : vfs_read(s->value, buf, n);
    if (s->kind == PIPE) {
        struct pipe *q = group->pipe+s->value;
        unsigned used = q->head - q->tail;
        if (write) {
            if ((p+1)->done || !(p+1)->fd[0].kind) return -M_EPIPE;
            if (used == CAPACITY) return WAIT;
            if (n > CAPACITY-used) n = CAPACITY-used;
            for (unsigned j = 0; j < n; ++j) q->data[q->head++ % CAPACITY] = buf[j];
        } else {
            if (!used) return (p-1)->done || !(p-1)->fd[1].kind ? 0 : WAIT;
            if (n > used) n = used;
            for (unsigned j = 0; j < n; ++j) buf[j] = q->data[q->tail++ % CAPACITY];
        }
    } else if (write) {
        for (unsigned j = 0; j < n; ++j) uart_write(buf[j]);
    } else {
        unsigned left = group->ready-group->pos;
        if (!left && !group->eof) return WAIT;
        if (n > left) n = left;
        for (unsigned j = 0; j < n; ++j) buf[j] = group->line[group->pos++ % CAPACITY];
    }
    return (int)n;
}

static int keyboard(int c) {
    if (c == -2 || c == -3 || c == 3) return -1;
    if (c < 0) return 0;
    if (group->cr && c == 10) { group->cr = 0; return 0; }
    group->cr = c == 13;
    if (group->eof || group->child[0].fd[0].kind != CONSOLE) return 0;
    // Commit complete lines without overwriting queued input on a USB burst.
    unsigned end = group->ready + group->typed;
    if (c == 4 || c == 10 || c == 13) {
        if (c == 4) group->eof = 1;
        else {
            if (end-group->pos >= CAPACITY) return -1;
            uart_write('\n');
            group->line[end % CAPACITY] = '\n';
            ++group->typed;
        }
        group->ready += group->typed;
        group->typed = 0;
    } else if (c == 8 || c == 127 || c == 21) {
        while (group->typed) {
            --group->typed;
            put("\b \b");
            if (c != 21) break;
        }
    } else if (c == 9 || (c >= 32 && c <= 126)) {
        if (end-group->pos >= CAPACITY-1) return -1;
        group->line[end % CAPACITY] = c;
        ++group->typed;
        uart_write(c);
    }
    return 1;
}

// Blocked calls own their saved frame. Leave empty reads and full writes
// blocked, so another runnable stage can move the pipe forward.
static void service(void) {
    for (;;) {
        unsigned alive = 0, progress = 0;
        for (unsigned i = 0; i < group->plan.count; ++i) {
            struct process *p = group->child+i;
            if (p->done) continue;
            ++alive;
            unsigned *frame = p->request;
            if (!frame) continue;
            int rc = transfer(i, frame);
            if (rc == WAIT) continue;
            if (rc == -M_EPIPE) { task_kill(p->pid); continue; } // default SIGPIPE action
            unsigned key = app_lock();
            frame[0] = (unsigned)rc;
            p->request = 0;
            native_resume(p->pid);
            app_unlock(key);
            ++progress;
        }
        if (!alive) return;
        int input = keyboard(board_read());
        if (input < 0) {
            put("^C\n");
            for (unsigned i = 0; i < group->plan.count; ++i)
                task_kill(group->child[i].pid);
            return;
        }
        if (!input && !progress) task_sleep(1);
    }
}

static void execute(void) {
    unsigned count = group->plan.count;
    struct process *last = &group->child[count-1];
    for (unsigned i = 0; i < count; ++i) {
        if (!applet(group->plan.stage[i].argv[0])) {
            put("rescue: unknown utility\n");
            stats.code = 127;
            return;
        }
    }
    if (upload_active()) { put("rescue: upload in progress\n"); return; }
    if (!guest_console_free()) { put("rescue: stop user job first\n"); return; }
#ifdef XIAO
    if (s140_status() != S140_OFF || *(volatile unsigned *)0xe000ed08u != 0x27000) {
        put("rescue: use ble off first\n"); return;
    }
#endif
    if (((*(volatile unsigned *)0xe000ed90u >> 8) & 255) < 3) {
        put("rescue: MPU unavailable\n"); return;
    }
    unsigned free_slots = 0;
    for (unsigned i = 3; i < TASK_SLOTS; ++i) if (!task_info(i).kind) ++free_slots;
    if (free_slots < count) { put("rescue: job table full\n"); return; }

    for (unsigned i = 0; i < count; ++i) {
        struct process *p = group->child+i;
        p->fd[0] = i ? (struct file){PIPE, i-1} : (struct file){CONSOLE, 0};
        p->fd[1] = i+1 < count ? (struct file){PIPE, i} : (struct file){CONSOLE, 0};
        p->fd[2].kind = CONSOLE;
        // The upload buffer is never in use while the native shell is busy.
        for (unsigned *w = (unsigned *)N_LOW(i); w < (unsigned *)N_TOP(i);) *w++ = 0;
        for (unsigned *w = (unsigned *)N_DATA(i); w < (unsigned *)(N_DATA(i)+4096);) *w++ = 0;
    }
    if (group->plan.input && open_fd(group->child[0].fd, group->plan.input, M_O_RDONLY)) {
        put("rescue: cannot open input\n");
        return;
    }
    if (group->plan.output && open_fd(last->fd+1, group->plan.output,
                                      group->plan.append ? M_O_APPEND : M_O_TRUNC)) {
        put("rescue: cannot open output\n");
        return;
    }
    unsigned start = milliseconds();
    for (unsigned i = 0; i < count; ++i) {
        unsigned pid = task_spawn(TASK_BSD, i);
        if (!pid) {
            while (i) task_kill(group->child[--i].pid);
            put("rescue: job table full\n");
            return;
        }
        group->child[i].pid = pid;
    }
    service();
    stats.ms = milliseconds() - start;
    stats.count = count;
    stats.pid = last->pid;
    stats.code = last->reason == USER_KILLED ? 130 : last->code;
    for (unsigned i = 0; i < count; ++i) {
        if (group->child[i].reason != USER_FAULT) continue;
        put("rescue: user fault in "); put(group->plan.stage[i].argv[0]);
        put(" CFSR "); number(group->child[i].code); uart_write('\n');
        stats.code = 139;
    }
}

static void launch(const char *line) {
    struct group session = {0};
    group = &session;
    stats.count = stats.calls = stats.pid = stats.ms = 0;
    stats.code = 1;
    int rc = native_parse(line, &session.plan);
    if (rc) {
        put(rc == -2 ? "rescue: command limit\n" : "rescue: syntax error\n");
        stats.code = 2;
    } else {
        execute();
        for (unsigned i = 0; i < session.plan.count; ++i)
            for (unsigned fd = 0; fd < M_FD_MAX; ++fd)
                close_fd(session.child[i].fd+fd);
    }
    group = 0;
}

int native_command(const unsigned char *bytes, unsigned length) {
    if (!length || length > N_LINE) return 0;
    char line[N_LINE+1], cmd[N_LINE+1];
    int special = 0;
    for (unsigned i = 0; i < length; ++i) {
        char ch = bytes[i];
        line[i] = ch;
        if (ch == '|' || ch == '<' || ch == '>' || ch == 39 || ch == '"') special = 1;
    }
    line[length] = 0;
    unsigned n = 0;
    while (line[n] && line[n] != ' ' && line[n] != '|' && line[n] != '<' && line[n] != '>') {
        cmd[n] = line[n];
        ++n;
    }
    cmd[n] = 0;
    const char *rest = line+n;
    while (*rest == ' ') ++rest;
    if (same(cmd, "run") && starts(rest, "/rescue/")) { launch(rest); return 1; }
    if (same(cmd, "native")) {
        if (same(rest, "stats")) {
            put("ARM Thumb-2 stages "); number(stats.count);
            put(" pid "); number(stats.pid);
            put(" exit "); number(stats.code);
            put(" calls "); number(stats.calls);
            put(" time "); number(stats.ms); put(" ms\n");
        } else launch(*rest ? rest : "rescue --list");
        return 1;
    }
    if (!applet(cmd)) return 0;
    // Keep existing console commands and flash syntax for simple lines.
    // /rescue/NAME and rescue NAME always select the userspace utility.
    if (!special && *rest != '-' && !starts(rest, "/rescue") &&
        (same(cmd,"echo") || same(cmd,"ls") || same(cmd,"rm") || (same(cmd,"cat") && *rest)))
        return 0;
    launch(line);
    return 1;
}
