// SwiftBSD-M namespace. All operations, including deferred user requests,
// run on the console thread so flash transactions and RAM moves serialize.
#include "vfs.h"
#include "sensors.h"
#include "flashfs.h"
#include "mabi.h"
#include "platform.h"
#ifdef WITH_NATIVE
#include "native.h"
#endif

enum { RAM_FILES = 32, RAM_BYTES = 32768, FIRST_FD = 3 };
// Internal access mode for guest /tmp handles, never accepted by vfs_open.
enum { TMP_RDWR = M_O_APPEND + 1, ANONYMOUS = 1 };
enum kind { CLOSED, BIN, TMP, FLASH, LED, ZERO, NUL, RESCUE, UPTIME, STATUS, DIRECTORY, SENSOR_BASE };
struct file {
    char path[M_PATH_MAX + 1];
    unsigned size;
};
struct handle {
    int kind;
    unsigned flags, offset;
    union {
        struct file *file;
        char name[24];
        char text[112]; // Snapshot at open, so short reads agree.
    };
};
static struct file files[RAM_FILES];
static struct handle handles[M_FD_MAX - FIRST_FD];
#if defined(__arm__)
__attribute__((section(".vfsram")))
#endif
static unsigned char pool[RAM_BYTES];
static unsigned used;

static int same(const char *a, const char *b) {
    while (*a && *a == *b) { ++a; ++b; }
    return *a == *b;
}

static int starts(const char *s, const char *prefix) {
    while (*prefix) if (*s++ != *prefix++) return 0;
    return 1;
}

static unsigned length(const char *s) {
    unsigned n = 0;
    while (s[n]) ++n;
    return n;
}

static char *copy(char *dst, const char *s) {
    while (*s) *dst++ = *s++;
    *dst = 0;
    return dst;
}

static char *decimal(char *dst, unsigned n) {
    if (n >= 10) dst = decimal(dst, n / 10);
    *dst++ = '0' + n % 10;
    *dst = 0;
    return dst;
}

static void print(const char *s) {
    while (*s) uart_write(*s++);
}

static void number(unsigned n) {
    char buf[11];
    decimal(buf, n);
    print(buf);
}

// Only canonical decimal PIDs are accepted. Return the first byte after
// /proc/PID or a null pointer for a malformed component or vanished task.
static const char *process(const char *p, TaskInfo *out) {
    if (*p < '0' || *p > '9' || (*p == '0' && p[1] >= '0' && p[1] <= '9')) return 0;
    unsigned pid = 0;
    while (*p >= '0' && *p <= '9') {
        unsigned digit = *p++ - '0';
        if (pid > (~0u - digit) / 10) return 0;
        pid = pid * 10 + digit;
    }
    for (unsigned i = 0; i < TASK_SLOTS; ++i) {
        TaskInfo t = task_info(i);
        if (t.kind && t.pid == pid) { *out = t; return p; }
    }
    return 0;
}

static int resolve(const char *path, TaskInfo *task) {
    if (!path || *path != '/') return -M_EINVAL;
    unsigned len = length(path);
    if (len > M_PATH_MAX) return -M_ENAMETOOLONG;
    if (same(path, "/") || same(path, "/tmp") || same(path, "/bin") ||
        same(path, "/flash") || same(path, "/dev") || same(path, "/dev/led") ||
        same(path, "/proc")) return DIRECTORY;
#ifdef WITH_NATIVE
    if (same(path, "/rescue")) return DIRECTORY;
    if (starts(path, "/rescue/")) {
        for (unsigned i = 0; native_name(i); ++i)
            if (same(path+8, native_name(i))) return RESCUE;
        return -M_ENOENT;
    }
#endif
    if (same(path, "/dev/led/red")) return LED;
    if (same(path, "/dev/null")) return NUL;
    if (same(path, "/dev/zero")) return ZERO;
    if (same(path, "/dev/imu0")) return SENSOR_BASE + SENSOR_IMU;
    if (same(path, "/dev/accel0")) return SENSOR_BASE + SENSOR_ACCEL;
    if (same(path, "/dev/gyro0")) return SENSOR_BASE + SENSOR_GYRO;
    if (same(path, "/dev/audio0")) return SENSOR_BASE + SENSOR_AUDIO;
    if (same(path, "/proc/uptime")) return UPTIME;
    if (starts(path, "/proc/")) {
        const char *rest = process(path + 6, task);
        if (!rest) return -M_ENOENT;
        if (!*rest) return DIRECTORY;
        return same(rest, "/status") ? STATUS : -M_ENOENT;
    }
    int kind;
    if (starts(path, "/bin/")) kind = BIN;
    else if (starts(path, "/tmp/")) kind = TMP;
    else if (starts(path, "/flash/")) kind = FLASH;
    else return -M_ENOENT;
    const char *name = path + (kind == FLASH ? 7 : 5);
    if (kind == FLASH && len > 7 + 23) return -M_ENAMETOOLONG;
    if (!*name || same(name, ".") || same(name, "..")) return -M_EINVAL;
    for (; *name; ++name) {
        char c = *name;
        if ((c < 'a' || c > 'z') && (c < 'A' || c > 'Z') && (c < '0' || c > '9')
            && c != '-' && c != '_' && c != '.') return -M_EINVAL;
    }
    return kind;
}

// Pack RAM files in directory slot order. Handles retain the slot, never
// a pointer into movable data. No holes, allocator or separate scratch copy.
static struct file *lookup(const char *path, int create) {
    struct file *vacant = 0;
    for (unsigned i = 0; i < RAM_FILES; ++i) {
        if (same(files[i].path, path)) return files + i;
        if (!files[i].path[0] && !vacant) vacant = files + i;
    }
    if (!create) return 0;
    return vacant;
}

static unsigned start(const struct file *f) {
    unsigned offset = 0;
    for (const struct file *p = files; p < f; ++p) offset += p->size;
    return offset;
}

static int resize(struct file *f, unsigned size) {
    if (size > RAM_BYTES - (used - f->size)) return -M_ENOSPC;
    unsigned tail = start(f) + f->size;
    if (size > f->size) {
        unsigned extra = size - f->size;
        for (unsigned i = used; i > tail; --i) pool[i - 1 + extra] = pool[i - 1];
        for (unsigned i = 0; i < extra; ++i) pool[tail + i] = 0;
    } else if (size < f->size) {
        for (unsigned i = tail; i < used; ++i) pool[i - (f->size - size)] = pool[i];
    }
    used = used - f->size + size;
    f->size = size;
    return 0;
}

// Check sizes before modifying any existing content, including on replacement.
static int store(const char *path, const unsigned char *data, unsigned n, int append) {
    struct file *f = lookup(path, 1);
    if (!f) return -M_ENOSPC;
    unsigned pos = append ? f->size : 0;
    if (n > RAM_BYTES - pos || resize(f, pos + n)) return -M_ENOSPC;
    copy(f->path, path);
    unsigned at = start(f) + pos;
    for (unsigned i = 0; i < n; ++i) pool[at + i] = data[i];
    return (int)f->size;
}

int vfs_installable(const char *path) {
    TaskInfo task;
    int kind = resolve(path, &task);
    return kind == BIN || kind == FLASH;
}

int vfs_install(const char *path, const unsigned char *data, unsigned size) {
    TaskInfo task;
    int kind = resolve(path, &task);
    if (kind < 0) return kind;
    if (size && !data) return -M_EFAULT;
    int rc;
    if (kind == BIN) rc = store(path, data, size, 0);
    else if (kind == FLASH) rc = fs_write(path + 7, data, size, 0);
    else return -M_EACCES;
    return rc < 0 ? rc : 0;
}

int vfs_fetch(const char *path, unsigned char *dest, unsigned capacity) {
    TaskInfo task;
    int kind = resolve(path, &task);
    if (kind < 0) return kind;
    if (!dest && capacity) return -M_EFAULT;
    if (kind == FLASH) {
        int n = fs_size(path + 7);
        if (n < 0) return n;
        if ((unsigned)n > capacity) return -M_EFBIG;
        int got = fs_read(path + 7, 0, dest, (unsigned)n);
        return got < 0 || got == n ? got : -M_EIO;
    }
    if (kind != BIN) return -M_EACCES;
    struct file *f = lookup(path, 0);
    if (!f) return -M_ENOENT;
    if (f->size > capacity) return -M_EFBIG;
    unsigned at = start(f);
    for (unsigned i = 0; i < f->size; ++i) dest[i] = pool[at + i];
    return (int)f->size;
}

static const char *task_name(unsigned kind) {
    switch (kind) {
    case TASK_IDLE: return "idle";
    case TASK_SHELL: return "shell";
    case TASK_HEARTBEAT: return "heartbeat";
    case TASK_SPIN: return "spin";
    case TASK_COUNT: return "count";
    case TASK_SLEEP: return "sleep";
    case TASK_BLINK: return "blink";
    case TASK_USER: return "user";
    case TASK_BSD: return "rescue";
    default: return "unknown";
    }
}

static void status(char *text, TaskInfo t) {
    char *p = decimal(copy(text, "Pid: "), t.pid);
    p = copy(copy(p, "\nName: "), task_name(t.kind));
    p = copy(copy(p, "\nState: "), t.sleeping ? "sleep" : t.kind == TASK_SHELL ? "running" : "ready");
    p = decimal(copy(p, "\nRuns: "), t.runs);
    p = decimal(copy(p, "\nWork: "), t.work);
    copy(p, "\n");
}

int vfs_open(const char *path, unsigned flags) {
    if (flags > M_O_APPEND) return -M_EINVAL;
    TaskInfo task;
    int kind = resolve(path, &task);
    if (kind < 0) return kind;
    if (kind == DIRECTORY) return -M_EISDIR;
    if (flags && (kind == BIN || kind == FLASH || kind == RESCUE || kind == UPTIME || kind == STATUS ||
                  kind >= SENSOR_BASE))
        return -M_EROFS;
    unsigned slot = 0;
    while (slot < M_FD_MAX - FIRST_FD && handles[slot].kind) ++slot;
    if (slot == M_FD_MAX - FIRST_FD) return -M_EMFILE;
    struct handle *h = &handles[slot];
    if (kind == BIN || kind == TMP) {
        h->file = lookup(path, flags != M_O_RDONLY);
        if (!h->file) return flags ? -M_ENOSPC : -M_ENOENT;
        if (!h->file->path[0]) copy(h->file->path, path);
        if (flags == M_O_TRUNC) resize(h->file, 0);
    } else if (kind == FLASH) {
        int rc = fs_size(path + 7);
        if (rc < 0) return rc;
        copy(h->name, path + 7);
    } else if (kind >= SENSOR_BASE) {
        int rc = sensor_line(kind - SENSOR_BASE, h->text, sizeof h->text);
        if (rc) return rc;
    } else if (kind == STATUS) status(h->text, task);
    else if (kind == UPTIME) copy(decimal(h->text, milliseconds()), "\n");
    else if (kind == LED) copy(h->text, (led_mode(-1) & 1) ? "1\n" : "0\n");
    h->flags = flags;
    h->offset = 0;
    h->kind = kind;
    return (int)(slot + FIRST_FD);
}

static struct handle *handle(unsigned fd) {
    if (fd < FIRST_FD || fd >= M_FD_MAX || !handles[fd - FIRST_FD].kind) return 0;
    return &handles[fd - FIRST_FD];
}

int vfs_open_tmp(const char *path, int truncate) {
    TaskInfo task;
    int kind = resolve(path, &task);
    if (kind != TMP) return kind < 0 ? kind : -M_EROFS;
    int fd = vfs_open(path, truncate ? M_O_TRUNC : M_O_APPEND);
    if (fd >= 0) handle(fd)->flags = TMP_RDWR;
    return fd;
}

int vfs_seek_tmp(unsigned fd, unsigned pos) {
    struct handle *h = handle(fd);
    if (!h || h->flags != TMP_RDWR) return -M_EBADF;
    if (pos > RAM_BYTES) return -M_EFBIG;
    h->offset = pos;
    return 0;
}

int vfs_size_tmp(unsigned fd) {
    struct handle *h = handle(fd);
    return h && h->flags == TMP_RDWR ? (int)h->file->size : -M_EBADF;
}

int vfs_read(unsigned fd, unsigned char *dest, unsigned count) {
    struct handle *h = handle(fd);
    if (!h || (h->flags && h->flags != TMP_RDWR)) return -M_EBADF;
    if (count > M_IO_MAX) return -M_EINVAL;
    if (!count || h->kind == NUL) return 0;
    if (!dest) return -M_EFAULT;
    if (h->kind == ZERO) {
        for (unsigned i = 0; i < count; ++i) dest[i] = 0;
        return (int)count;
    }
    if (h->kind == FLASH) {
        int n = fs_read(h->name, h->offset, dest, count);
        if (n > 0) h->offset += n;
        return n;
    }
    const unsigned char *src;
    unsigned size;
#ifdef WITH_NATIVE
    if (h->kind == RESCUE) {
        src = (const unsigned char *)N_ROM;
        size = (unsigned)native_file_size;
    } else
#endif
    if (h->kind == BIN || h->kind == TMP) {
        src = pool + start(h->file);
        size = h->file->size;
    } else {
        src = (const unsigned char *)h->text;
        size = length(h->text);
    }
    if (h->offset >= size) return 0;
    if (count > size - h->offset) count = size - h->offset;
    for (unsigned i = 0; i < count; ++i) dest[i] = src[h->offset++];
    return (int)count;
}

static int set_led(const unsigned char *src, unsigned n) {
    if (n == 5 && src[0] == 'b' && src[1] == 'l' && src[2] == 'i' &&
        src[3] == 'n' && src[4] == 'k') {
        led_mode(2);
        return 5;
    }
    if ((n != 1 && (n != 2 || src[1] != '\n')) || (src[0] != '0' && src[0] != '1'))
        return -M_EINVAL;
    led_mode(src[0] - '0');
    return (int)n;
}

int vfs_write(unsigned fd, const unsigned char *src, unsigned count) {
    struct handle *h = handle(fd);
    if (!h || !h->flags) return -M_EBADF;
    if (count > M_IO_MAX) return -M_EINVAL;
    if (!count) return 0;
    if (!src) return -M_EFAULT;
    if (h->kind == NUL || h->kind == ZERO) return (int)count;
    if (h->kind == LED) return set_led(src, count);
    if (h->kind != TMP) return -M_EROFS;
    struct file *f = h->file;
    unsigned pos = h->flags == M_O_APPEND ? f->size : h->offset;
    if (count > RAM_BYTES - pos) return -M_ENOSPC;
    if (pos + count > f->size && resize(f, pos + count)) return -M_ENOSPC;
    unsigned at = start(f) + pos;
    for (unsigned i = 0; i < count; ++i) pool[at + i] = src[i];
    h->offset = pos + count;
    return (int)count;
}

int vfs_close(unsigned fd) {
    struct handle *h = handle(fd);
    if (!h) return -M_EBADF;
    struct file *f = h->kind == TMP ? h->file : 0;
    h->kind = CLOSED;
    if (f && f->path[0] == ANONYMOUS) {
        for (unsigned i = 0; i < M_FD_MAX - FIRST_FD; ++i)
            if (handles[i].kind == TMP && handles[i].file == f) return 0;
        resize(f, 0);
        f->path[0] = 0;
    }
    return 0;
}

void vfs_close_all(void) {
    for (unsigned fd = FIRST_FD; fd < M_FD_MAX; ++fd) vfs_close(fd);
}

// Enumerate virtual nodes without opening, sampling or taking ownership
// of a descriptor. The caller has already resolved the directory path.
static const char *virtual_entry(const char *path, unsigned index, char *pid) {
#ifdef WITH_NATIVE
    if (same(path, "/rescue")) return native_name(index);
    static const char *const root[] = { "bin", "dev", "flash", "proc", "rescue", "tmp" };
#else
    static const char *const root[] = { "bin", "dev", "flash", "proc", "tmp" };
#endif
    static const char *const dev[] = { "accel0", "audio0", "gyro0", "imu0", "led", "null", "zero" };
    if (same(path, "/")) return index < sizeof root / sizeof *root ? root[index] : 0;
    if (same(path, "/dev")) return index < sizeof dev / sizeof *dev ? dev[index] : 0;
    if (same(path, "/dev/led")) return index ? 0 : "red";
    if (starts(path, "/proc/")) return index ? 0 : "status";
    if (same(path, "/proc")) {
        if (!index) return "uptime";
        for (unsigned i = 0; i < TASK_SLOTS; ++i) {
            TaskInfo t = task_info(i);
            if (t.kind && !--index) {
                decimal(pid, t.pid);
                return pid;
            }
        }
    }
    return 0;
}

int vfs_dir(const char *path, unsigned index, char *name) {
    if (!path || !name) return -M_EFAULT;
    if (same(path, ".")) path = "/";
    TaskInfo task;
    int kind = resolve(path, &task);
    if (kind < 0) return kind;
    if (kind != DIRECTORY) {
        if ((kind == BIN || kind == TMP) && !lookup(path, 0)) return -M_ENOENT;
        if (kind == FLASH) {
            int size = fs_size(path + 7);
            if (size < 0) return size;
        }
        return -M_ENOTDIR;
    }
    if (same(path, "/flash")) return fs_dir(index, name);
    if (same(path, "/bin") || same(path, "/tmp")) {
        for (unsigned i = 0; i < RAM_FILES; ++i) {
            if (!starts(files[i].path, path)) continue;
            if (index) { --index; continue; }
            copy(name, files[i].path + 5);
            return 1;
        }
        return 0;
    }
    char pid[11];
    const char *leaf = virtual_entry(path, index, pid);
    if (!leaf) return 0;
    copy(name, leaf);
    return 1;
}

static int list(const char *path) {
    if (same(path, "/flash")) return fs_list();
    if (same(path, "/tmp") || same(path, "/bin")) {
        int empty = 1;
        for (unsigned i = 0; i < RAM_FILES; ++i) {
            const struct file *f = files + i;
            if (!starts(f->path, path)) continue;
            empty = 0;
            print(f->path + 5); print(" "); number(f->size); print("\n");
        }
        if (empty) print("(empty)\n");
    } else {
        char pid[11];
        for (unsigned i = 0;; ++i) {
            const char *leaf = virtual_entry(path, i, pid);
            if (!leaf) break;
            if (i) print("  ");
            print(leaf);
        }
        print("\n");
    }
    return 0;
}

static int remove_file(int kind, const char *path) {
    if (kind == FLASH) return fs_remove(path + 7);
    if (kind != BIN && kind != TMP) return -M_EROFS;
    struct file *f = lookup(path, 0);
    if (!f) return -M_ENOENT;
    for (unsigned i = 0; i < M_FD_MAX - FIRST_FD; ++i)
        if (handles[i].kind == kind && handles[i].file == f) return -M_EBUSY;
    resize(f, 0);
    f->path[0] = 0;
    return 0;
}

int vfs_remove_tmp(const char *path) {
    TaskInfo task;
    int kind = resolve(path, &task);
    if (kind < 0) return kind;
    if (kind != TMP) return -M_EROFS;
    int rc = remove_file(kind, path);
    if (rc != -M_EBUSY) return rc;
    // Preserve native busy semantics. Guest files lose their directory name
    // immediately but keep their slot and bytes until the last close.
    struct file *f = lookup(path, 0);
    for (unsigned i = 0; i < M_FD_MAX - FIRST_FD; ++i) {
        struct handle *h = &handles[i];
        if (h->kind == TMP && h->file == f && h->flags != TMP_RDWR) return rc;
    }
    f->path[0] = ANONYMOUS;
    return 0;
}

// The shell need not consume a userspace descriptor to inspect a task's files.
static int cat(int kind, const char *path, TaskInfo *task) {
    if (kind == TMP || kind == BIN) {
        const struct file *f = lookup(path, 0);
        if (!f) return -M_ENOENT;
        const unsigned char *p = pool + start(f);
        for (unsigned i = 0; i < f->size; ++i)
            uart_write(p[i] == '\n' || (p[i] >= 32 && p[i] <= 126) ? p[i] : '?');
        if (!f->size || p[f->size - 1] != '\n') uart_write('\n');
    } else if (kind == FLASH) {
        // Stream a potentially large flash file with one checksum pass.
        fs_command("cat", path + 7);
    } else if (kind >= SENSOR_BASE) {
        char text[112];
        int rc = sensor_line(kind - SENSOR_BASE, text, sizeof text);
        if (rc == -M_ENODEV) print("vfs: sensor off\n");
        else if (rc) return rc;
        else print(text);
    } else if (kind == STATUS) {
        char text[112];
        status(text, *task);
        print(text);
    } else if (kind == UPTIME) {
        number(milliseconds());
        print("\n");
    } else if (kind == LED) print((led_mode(-1) & 1) ? "1\n" : "0\n");
    else if (kind == ZERO) return -M_EINVAL; // Infinite stream, no unbounded cat.
    return 0;
}

static int command(const char *cmd, const char *args) {
    char path[M_PATH_MAX + 1];
    unsigned n = 0;
    while (*args && *args != ' ') {
        if (n == M_PATH_MAX) return -M_ENAMETOOLONG;
        path[n++] = *args++;
    }
    path[n] = 0;
    int ls = same(cmd, "ls"), append = same(cmd, "append");
    if (*args && !(same(cmd, "write") || append)) return -M_EINVAL;
    while (*args == ' ') ++args;
    if (ls && n > 1 && path[n - 1] == '/') path[n - 1] = 0;

    TaskInfo task;
    int kind = resolve(path, &task);
    if (kind < 0) return kind;
    if (ls) return kind == DIRECTORY ? list(path) : -M_ENOTDIR;
    if (kind == DIRECTORY) return -M_EISDIR;
    if (same(cmd, "cat")) return cat(kind, path, &task);
    if (same(cmd, "rm")) {
        int err = remove_file(kind, path);
        if (err) return err;
        print("removed\n");
        return 0;
    }
    const unsigned char *data = (const unsigned char *)args;
    unsigned size = length(args);
    int rc;
    if (kind == TMP) rc = store(path, data, size, append);
    else if (kind == LED) rc = set_led(data, size);
    else if (kind == FLASH) {
        rc = fs_write(path + 7, data, size, append);
        if (rc >= 0 && append) rc = fs_size(path + 7);
    } else if (kind == NUL || kind == ZERO) rc = (int)size;
    else return -M_EROFS;
    if (rc < 0) return rc;
    print(path); print(": "); number((unsigned)rc); print(" bytes\n");
    return 0;
}

int vfs_command(const char *cmd, const char *args) {
    if (*args != '/' || !(same(cmd, "ls") || same(cmd, "cat") || same(cmd, "write") ||
                          same(cmd, "append") || same(cmd, "rm"))) return 0;
    switch (command(cmd, args)) {
    case 0: break;
    case -M_ENOENT: print("vfs: not found\n"); break;
    case -M_EISDIR: print("vfs: is a directory\n"); break;
    case -M_ENOTDIR: print("vfs: not a directory\n"); break;
    case -M_EROFS: print("vfs: read-only\n"); break;
    case -M_EBUSY: print("vfs: busy\n"); break;
    case -M_ENAMETOOLONG: print("vfs: name too long\n"); break;
    case -M_ENOSPC: print("vfs: no space\n"); break;
    case -M_ENODEV: print("vfs: flash not mounted\n"); break;
    case -M_EIO: print("vfs: I/O error\n"); break;
    default: print("vfs: invalid argument\n"); break;
    }
    return 1;
}

// Only occupied entries have a valid size. The caller clears path[0] first.
void vfs_snapshot(struct m_file *out) {
    _Static_assert(RAM_FILES == M_FILE_COUNT, "snapshot file count");
    for (unsigned i = 0; i < RAM_FILES; ++i) {
        if (files[i].path[0] != '/') continue;
        out[i].size = files[i].size;
        copy((char *)out[i].path, files[i].path);
    }
}
