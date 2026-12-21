// Foreground native processes use the same PendSV, SVC and USB service loop
// as the Swift programs. Each stage sees just its private data and stack.
#include "native.h"
#include "native_path.h"
#include "platform.h"
#include "process.h"
#include "mabi.h"
#include "upload.h"
#include "vfs.h"
#ifdef XIAO
#include "s140.h"
#endif

static const char *const names[] = {
    "[",
#define CMD(name) #name,
#include "../../Userland/SwiftBSD-M/bsd/commands.def"
#undef CMD
    "rescue"
};
#define COUNT (sizeof names / sizeof names[0])
const char *native_name(unsigned i) { return i < COUNT ? names[i] : 0; }

enum { CLOSED, CONSOLE, PIPE, FILE_HANDLE, CAPTURE, WAIT = -1000, CAPACITY = 512 };
struct file { unsigned kind, value; };
struct process {
    unsigned pid;
    volatile unsigned done, reason;
    volatile int code;
    unsigned *volatile request;
    struct file fd[M_FD_MAX];
};
struct pipe { unsigned head, tail; unsigned char data[CAPACITY]; };
enum { HISTORY = 4, RECALL = 160 };
struct terminal {
    unsigned char line[CAPACITY];
    unsigned typed, ready, pos, cr, escape;
    unsigned char history[HISTORY][RECALL];
    unsigned size[HISTORY], last, back;
};
struct group {
    struct group *parent;
    unsigned shell, interrupted, captured;
    struct m_pipeline *capture;
    char cwd[M_PATH_MAX+1];
    struct native_plan plan;
    struct process child[N_STAGES];
    struct pipe pipe[N_STAGES-1];
    struct terminal *tty;
    unsigned eof;
};
static struct group *group; // Owned by the foreground shell until the last exit.
static struct { unsigned count, pid, ms, calls; int code; } stats;
static int spawn_wait(struct m_pipeline *job);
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
    const struct native_stage *stage = &group->plan.stage[i == N_SH ? 0 : i];
    // The top N_START bytes hold argv pointers and the original bounded strings.
    _Static_assert((N_ARGS + 1)*sizeof(char *) + M_WORDS <= N_START, "argv too large");
    char **argv = (char **)(N_TOP(i) - N_START);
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
    struct process *p = group->child + (i == N_SH ? 0 : i);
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
    case M_SYS_RUN:
        if (i != N_SH) { f[0] = -M_EPERM; return; }
        if (f[2] != sizeof(struct m_pipeline) || (f[1] & 3) ||
            !valid(i, f, f[1], sizeof(struct m_pipeline), 1)) goto fault;
        break;
    case M_SYS_GETCWD:
        if (!valid(i, f, f[1], M_PATH_MAX+1, 1)) goto fault;
        break;
    case M_SYS_INTERRUPTED: case M_SYS_TTY: break;
    case M_SYS_READ: case M_SYS_WRITE:
        if (f[3] > M_IO_MAX) { f[0] = -M_EINVAL; return; }
        if (f[3] && !valid(i, f, f[2], f[3], f[0] == M_SYS_READ)) goto fault;
        break;
    case M_SYS_CHDIR: case M_SYS_DIR: case M_SYS_OPEN: case M_SYS_UNLINK: {
        unsigned n = f[0] == M_SYS_OPEN ? f[3] : f[0] == M_SYS_DIR ? f[2] & 65535 : f[2];
        if (!n || n > M_PATH_MAX) { f[0] = -M_EINVAL; return; }
        if (!valid(i, f, f[1], n, 0) ||
            (f[0] == M_SYS_DIR && !valid(i, f, f[3], M_PATH_MAX+1, 1))) goto fault;
        break;
    }
    case M_SYS_CLOSE: break;
    default: f[0] = -M_ENOSYS; return;
    }
    group->child[i == N_SH ? 0 : i].request = f;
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
    char absolute[M_PATH_MAX+1];
    int rc = native_path(group->cwd, path, absolute);
    if (rc) return rc;
    int v = vfs_open(absolute, flags);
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
    if (f[0] != M_SYS_OPEN) {
        char absolute[M_PATH_MAX+1], name[M_PATH_MAX+1];
        int rc = native_path(group->cwd, path, absolute);
        if (rc) return rc;
        if (f[0] == M_SYS_DIR) return vfs_dir(absolute, f[2] >> 16, (char *)f[3]);
        if (f[0] == M_SYS_UNLINK) return vfs_remove_tmp(absolute);
        if (!group->shell) return -M_EPERM;
        rc = vfs_dir(absolute, 0, name);
        if (rc < 0) return rc;
        for (unsigned j = 0; (group->cwd[j] = absolute[j]); ++j) {}
        return 0;
    }
    for (unsigned fd = 3; fd < M_FD_MAX; ++fd) {
        if (p->fd[fd].kind) continue;
        int rc = open_fd(&p->fd[fd], path, f[2]);
        return rc ? rc : (int)fd;
    }
    return -M_EMFILE;
}

static int transfer(unsigned i, unsigned *f) {
    struct process *p = group->child+i;
    if (f[0] == M_SYS_GETCWD) {
        char *dst = (char *)f[1];
        for (unsigned j = 0; (dst[j] = group->cwd[j]); ++j) {}
        return 0;
    }
    if (f[0] == M_SYS_TTY) return p->fd[0].kind == CONSOLE;
    if (group->interrupted && (f[0] == M_SYS_RUN || f[0] == M_SYS_INTERRUPTED ||
                               (f[0] == M_SYS_READ && !f[1]))) {
        group->interrupted = 0;
        return -M_EINTR;
    }
    if (f[0] == M_SYS_INTERRUPTED) return 0;
    if (f[0] == M_SYS_RUN) return spawn_wait((struct m_pipeline *)f[1]);
    if (f[0] == M_SYS_OPEN || f[0] == M_SYS_UNLINK || f[0] == M_SYS_DIR || f[0] == M_SYS_CHDIR)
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
    if (s->kind == CAPTURE) {
        if (group->captured + n >= M_CAPTURE) {
            group->captured = M_CAPTURE;
            return -M_ENOSPC;
        }
        for (unsigned j = 0; j < n; ++j) group->capture->result[group->captured++] = buf[j];
    } else if (s->kind == PIPE) {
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
        unsigned left = group->tty->ready-group->tty->pos;
        if (!left && !group->eof) return WAIT;
        if (n > left) n = left;
        for (unsigned j = 0; j < n; ++j) {
            buf[j] = group->tty->line[group->tty->pos++ % CAPACITY];
            if (buf[j] == '\n') return (int)j+1;
        }
    }
    return (int)n;
}

static int keyboard(int c) {
    struct terminal *t = group->tty;
    if (c == -2 || c == -3 || c == 3) return -1;
    if (c < 0) return 0;
    if (t->cr && c == 10) { t->cr = 0; return 0; }
    t->cr = c == 13;
    if (group->eof || (!group->parent && group->child[0].fd[0].kind != CONSOLE)) return 0;
    // Up/Down or Ctrl-P/Ctrl-N recall short commands from this session.
    if (group->shell && c == 27) { t->escape = 1; return 1; }
    if (t->escape) {
        if (t->escape == 1 && (c == '[' || c == 'O')) { t->escape = 2; return 1; }
        t->escape = 0;
        if (c == 'A' || c == 'B') c = c == 'A' ? 16 : 14;
        else if (c != 13 && c != 10 && c != 4) return 1;
    }
    if (group->shell && (c == 16 || c == 14)) {
        if (c == 16 && t->back < HISTORY && t->back < t->last) ++t->back;
        else if (c == 14 && t->back) --t->back;
        else return 1;
        while (t->typed) { put("\b \b"); --t->typed; }
        unsigned h = (t->last-t->back) % HISTORY;
        if (t->back && t->ready-t->pos+t->size[h] < CAPACITY)
            for (unsigned j = 0; j < t->size[h]; ++j) {
                unsigned char ch = t->history[h][j];
                t->line[(t->ready+t->typed++) % CAPACITY] = ch;
                uart_write(ch);
            }
        return 1;
    }
    // Commit complete lines without overwriting queued input on a USB burst.
    unsigned end = t->ready + t->typed;
    if (c == 4 || c == 10 || c == 13) {
        if (c == 4) group->eof = 1;
        else {
            if (end-t->pos >= CAPACITY) return -1;
            if (group->shell && t->typed && t->typed <= RECALL) {
                unsigned h = t->last++ % HISTORY;
                t->size[h] = t->typed;
                for (unsigned i = 0; i < t->typed; ++i)
                    t->history[h][i] = t->line[(t->ready+i) % CAPACITY];
            }
            t->back = 0;
            uart_write('\n');
            t->line[end % CAPACITY] = '\n';
            ++t->typed;
        }
        t->ready += t->typed;
        t->typed = 0;
    } else if (c == 8 || c == 127 || c == 21) {
        while (t->typed) {
            --t->typed;
            put("\b \b");
            if (c != 21) break;
        }
    } else if (c == 9 || (c >= 32 && c <= 126)) {
        if (end-t->pos >= CAPACITY-1) return -1;
        t->line[end % CAPACITY] = c;
        ++t->typed;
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
        int ch = board_read();
        int input = keyboard(ch);
        if (input < 0) {
            put("^C\n");
            group->interrupted = 1;
            group->tty->typed = group->tty->ready = group->tty->pos = group->eof = 0;
            group->tty->back = group->tty->escape = 0;
            if (group->shell && ch == 3) {
                continue;
            }
            if (group->parent && ch == -3) group->parent->eof = 1;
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
        struct native_stage *stage = group->plan.stage+i;
        const char *name = applet(stage->argv[0]);
        if (!name) {
            if (group->parent) { put(stage->argv[0]); put(": not found\n"); }
            else put("rescue: unknown utility\n");
            stats.code = 127;
            return;
        }
        if (same(name,"rescue") && stage->argc > 1) {
            name = stage->argv[1];
            for (const char *c = name; *c; ++c) if (*c == '/') name = c+1;
        }
        if (same(name,"sh")) {
            if (count != 1 || group->parent) {
                put("sh: nested shell or shell pipeline unavailable\n");
                stats.code = 2;
                return;
            }
            group->shell = 1;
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
        unsigned slot = group->shell ? N_SH : i;
        // The upload buffer is never in use while the native shell is busy.
        for (unsigned *w = (unsigned *)N_LOW(slot); w < (unsigned *)N_TOP(slot);) *w++ = 0;
        for (unsigned *w = (unsigned *)N_DATA(slot); w < (unsigned *)(N_DATA(slot)+4096);) *w++ = 0;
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
    if (group->parent) {
        struct file *stdio = group->parent->child[0].fd;
        if (!group->plan.input) group->child[0].fd[0] = stdio[0];
        if (!group->plan.output)
            last->fd[1] = group->capture ? (struct file){CAPTURE, 0} : stdio[1];
    }
    unsigned start = milliseconds();
    for (unsigned i = 0; i < count; ++i) {
        unsigned pid = task_spawn(TASK_BSD, group->shell ? N_SH : i);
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
    struct terminal tty = {0};
    session.tty = &tty;
    session.cwd[0] = '/';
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

// sh stays blocked in SVC while the console schedules its children.
// Only one level is possible. Pipeline tasks cannot issue RUN.
static int spawn_wait(struct m_pipeline *job) {
    _Static_assert(M_STAGES == N_STAGES && M_ARGS == N_ARGS, "pipeline ABI");
    struct group child = {0};
    unsigned count = job->count;
    if (!count || count > N_STAGES || job->input[M_PATH_MAX] || job->output[M_PATH_MAX])
        return -M_EINVAL;
    child.plan.count = count;
    unsigned at = 0;
    for (unsigned i = 0; i < count; ++i) {
        struct native_stage *stage = child.plan.stage+i;
        stage->argc = job->argc[i];
        if (!stage->argc || stage->argc > N_ARGS) return -M_EINVAL;
        for (unsigned j = 0; j < stage->argc; ++j) {
            if (at >= M_WORDS || (!j && !job->argv[at])) return -M_EINVAL;
            stage->argv[j] = job->argv + at;
            while (at < M_WORDS && job->argv[at]) ++at;
            if (at++ >= M_WORDS) return -M_EINVAL;
        }
    }
    if (*job->input) child.plan.input = job->input;
    if (*job->output) child.plan.output = job->output;
    child.plan.append = job->append;
    if (job->capture) child.capture = job;
    for (unsigned j = 0; (child.cwd[j] = group->cwd[j]); ++j) {}
    child.tty = group->tty;
    child.parent = group;
    group = &child;
    stats.code = 1;
    execute();
    for (unsigned i = 0; i < count; ++i) {
        for (unsigned fd = 0; fd < M_FD_MAX; ++fd) {
            if (!fd && !i && !child.plan.input) continue; // borrowed stdin
            if (fd == 1 && i+1 == count && !child.plan.output) continue;
            close_fd(child.child[i].fd+fd);
        }
    }
    group = child.parent;
    if (child.interrupted) return -M_EINTR;
    if (child.captured >= M_CAPTURE) return -M_ENOSPC;
    job->result[child.captured] = 0;
    return stats.code;
}
