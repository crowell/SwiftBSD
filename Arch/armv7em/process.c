// The RAM-loaded ELF slot can coexist with the separate flash-resident
// rescue processes. PendSV runs all user code with CONTROL.nPRIV set.
#include "platform.h"
#include "mabi.h"
#include "process.h"
#include "native.h"
#include "elfload.h"
#include "upload.h"
#include "vfs.h"
#include "net.h"
#include "peripherals.h"
#include "sensors.h"
#ifdef XIAO
#include "cdc.h"
#include "s140.h"
#endif

#define REG(addr) (*(volatile unsigned *)(addr))
#define MPU_TYPE REG(0xe000ed90u)
#define MPU_CTRL REG(0xe000ed94u)
#define MPU_RNR  REG(0xe000ed98u)
#define MPU_RBAR REG(0xe000ed9cu)
#define MPU_RASR REG(0xe000eda0u)
#define VTOR     REG(0xe000ed08u)
#define CFSR     REG(0xe000ed28u)
#define HFSR     REG(0xe000ed2cu)
#define PSP_RETURN 0xfffffffdu

#ifdef WITH_NATIVE
__attribute__((section(".staging")))
#endif
_Alignas(4) unsigned char image_buffer[UPLOAD_LIMIT];
static unsigned *volatile request;
static unsigned owned_fds; // VFS handles belonging to the RAM-loaded program
_Static_assert(M_FD_MAX <= 32, "descriptor mask");
static volatile unsigned cleanup, last_pid, last_reason;
static volatile int last_result;
extern const unsigned char httpd_begin[], httpd_end[];
static unsigned httpd_pid; // Owned by the console task, like the TCP listener.

static void sync(void) { __asm__ volatile("dsb\nisb" ::: "memory"); }

static void region(unsigned index, unsigned base, unsigned bits, unsigned access) {
    MPU_RNR = index;
    MPU_RBAR = base;
    // Normal SRAM, non-cacheable, size = 2^bits.
    MPU_RASR = access | (1u << 19) | ((bits - 1) << 1) | 1;
}

static void clear_unused(unsigned count) {
    for (unsigned i = 3; i < count; ++i) {
        MPU_RNR = i;
        MPU_RASR = 0;
    }
}

static int protect(void) {
    unsigned count = (MPU_TYPE >> 8) & 255;
    if (count < 3 || MPU_CTRL) return 0;
    const unsigned rx = 6u << 24, rw = (3u << 24) | (1u << 28);
    clear_unused(count);
    region(0, ELF_CODE_BASE, 15, rx);
    region(1, ELF_DATA_BASE, 14, rw);
    region(2, USER_STACK_BASE, 14, rw | (1u << 8));
    sync();
    MPU_CTRL = 5; // ENABLE, privileged default map for the kernel
    sync();
    return 1;
}

static void unprotect(void) {
    sync();
    MPU_CTRL = 0;
    sync();
}

#ifdef WITH_NATIVE
void user_map(unsigned slot) {
    if (MPU_CTRL) unprotect();
    if (!slot) return;
    if (slot == 1) {
        if (!protect()) power_off();
        return;
    }
    unsigned i = slot - 2;
    const unsigned rx = 6u << 24, rw = (3u << 24) | (1u << 28);
    clear_unused((MPU_TYPE >> 8) & 255);
    region(0, N_ROM, 16, rx);
    region(1, N_DATA(i), 12, rw);
    region(2, N_STACK(i), i == N_SH ? 14 : 13, rw | (1u << 8));
    sync();
    MPU_CTRL = 5;
    sync();
}
#endif

void user_stopped(unsigned pid, unsigned reason, int result) {
    request = 0;
    last_pid = pid;
    last_reason = reason;
    last_result = result;
    cleanup = 1;
    unprotect();
}

void user_fault(unsigned returning) {
    // A failed stacking operation can leave PSP invalid. Never follow it here.
    if (returning != PSP_RETURN || !task_current_user()) power_off();
    unsigned cause = CFSR;
    CFSR = cause;
    HFSR = HFSR & (1u << 30);
    task_exit_user(USER_FAULT, (int)cause);
}

static int inside(unsigned addr, unsigned n, unsigned lo, unsigned hi) {
    return addr >= lo && addr <= hi && n <= hi - addr;
}

static int user_bytes(const unsigned *frame, unsigned addr, unsigned n, int writable) {
    // Only the live stack above the exception frame is valid for I/O.
    unsigned top = (unsigned)(frame + 8) + ((frame[7] & 512u) ? 4 : 0);
    return inside(addr, n, ELF_DATA_BASE, ELF_DATA_BASE + ELF_DATA_SIZE) ||
           inside(addr, n, top, USER_STACK_TOP) ||
           (!writable && inside(addr, n, ELF_CODE_BASE, ELF_CODE_BASE + ELF_CODE_SIZE));
}

void user_svc(unsigned *f, unsigned returning) {
    unsigned pid = task_current_user();
    if (returning != PSP_RETURN || !pid) power_off();
#ifdef WITH_NATIVE
    if (native_current()) {
        native_svc(native_current()-1, f);
        return;
    }
#endif
    if (((unsigned)f & 7) || !inside((unsigned)f, 32, USER_STACK_LOW + 32, USER_STACK_TOP) ||
        !inside(f[6] - 2, 2, ELF_CODE_BASE, ELF_CODE_BASE + ELF_CODE_SIZE) ||
        (f[6] & 1) || *(const unsigned short *)(f[6] - 2) != 0xdf01u) {
        task_exit_user(USER_FAULT, 0);
        return;
    }
    task_work();
    switch (f[0]) {
    case M_SYS_EXIT:
        task_exit_user(USER_EXIT, (int)f[1]);
        return;
    case M_SYS_GETPID: f[0] = pid; return;
    case M_SYS_UPTIME: f[0] = milliseconds(); return;
    case M_SYS_SLEEP:
        if (f[1] > 86400000) { f[0] = -M_EINVAL; return; }
        f[0] = 0;
        task_sleep(f[1]);
        return;
    case M_SYS_YIELD:
        f[0] = 0;
        task_request_switch();
        return;
    case M_SYS_OPEN:
        if (!f[3] || f[3] > M_PATH_MAX) { f[0] = -M_EINVAL; return; }
        if (!user_bytes(f, f[1], f[3], 0)) { f[0] = -M_EFAULT; return; }
        break;
    case M_SYS_READ:
    case M_SYS_WRITE:
        if (f[3] > M_IO_MAX) { f[0] = -M_EINVAL; return; }
        if (f[3] && !user_bytes(f, f[2], f[3], f[0] == M_SYS_READ)) {
            f[0] = -M_EFAULT;
            return;
        }
        break;
    case M_SYS_HTTP_RECV:
    case M_SYS_HTTP_SEND:
    case M_SYS_SNAPSHOT:
        if (pid != httpd_pid) { f[0] = -M_EACCES; return; }
        if ((f[0] == M_SYS_HTTP_RECV && f[3] != M_HTTP_HEADER) ||
            (f[0] == M_SYS_HTTP_SEND && f[3] > M_HTTP_CHUNK) ||
            (f[0] == M_SYS_SNAPSHOT && (f[3] != sizeof(struct m_snapshot) || (f[2] & 3)))) {
            f[0] = -M_EINVAL;
            return;
        }
        if (!user_bytes(f, f[2], f[3], f[0] != M_SYS_HTTP_SEND)) {
            f[0] = -M_EFAULT;
            return;
        }
        break;
    case M_SYS_CLOSE: break;
    default: f[0] = -M_ENOSYS; return;
    }
    // The caller stays blocked. Its frame and buffers remain stable until
    // the shell has completed the operation or killed this job.
    request = f;
    task_suspend_user();
}

static void snapshot(struct m_snapshot *s) {
    _Static_assert(TASK_SLOTS == M_TASK_COUNT, "snapshot task count");
    s->ms = milliseconds();
    unsigned mode = led_mode(-1);
    s->led = mode & 2 ? 2 : mode;
    s->adc = adc_sample(0);
    sensor_snapshot(s);
    s->rx = net_stats.rx;
    s->tx = net_stats.tx;
    for (unsigned i = 0; i < TASK_SLOTS; ++i) {
        TaskInfo t = task_info(i);
        s->tasks[i] = (struct m_task){ t.pid, t.kind, t.sleeping, t.runs, t.work };
    }
    for (unsigned i = 0; i < M_FILE_COUNT; ++i) s->files[i].path[0] = 0;
    vfs_snapshot(s->files);
}

static int do_io(const unsigned *f) {
    if (f[0] == M_SYS_SNAPSHOT) {
        snapshot((struct m_snapshot *)f[2]);
        return 0;
    }
    if (f[0] == M_SYS_HTTP_RECV) {
        int token = net_receive((unsigned char *)f[2], f[3]);
        return token ? token : -M_EAGAIN;
    }
    if (f[0] == M_SYS_HTTP_SEND)
        return net_send(f[1] & ~M_HTTP_FINAL, (const unsigned char *)f[2], f[3],
                        (f[1] & M_HTTP_FINAL) != 0);
    if (f[0] == M_SYS_OPEN) {
        const char *src = (const char *)f[1];
        char path[M_PATH_MAX + 1];
        for (unsigned i = 0; i < f[3]; ++i) {
            if (!src[i]) return -M_EINVAL;
            path[i] = src[i];
        }
        path[f[3]] = 0;
        int fd = vfs_open(path, f[2]);
        if (fd >= 0) owned_fds |= 1u << fd;
        return fd;
    }
    if (f[1] >= M_FD_MAX || (f[1] >= 3 && !(owned_fds & (1u << f[1]))))
        return -M_EBADF;
    if (f[0] == M_SYS_CLOSE) {
        owned_fds &= ~(1u << f[1]);
        return vfs_close(f[1]);
    }
    unsigned char *buf = (unsigned char *)f[2];
    if (f[0] == M_SYS_READ) return vfs_read(f[1], buf, f[3]);
    if (f[1] == 1 || f[1] == 2) {
        for (unsigned i = 0; i < f[3]; ++i) uart_write(buf[i]);
        return (int)f[3];
    }
    return vfs_write(f[1], buf, f[3]);
}

// Serialized with shell I/O. USB, UART and flash are never used inside SVC.
void user_service(void) {
    if (cleanup) {
        if (httpd_pid) {
            net_listen(0);
            httpd_pid = 0;
        }
        for (unsigned fd = 3; fd < M_FD_MAX; ++fd)
            if (owned_fds & (1u << fd)) vfs_close(fd);
        owned_fds = 0;
        cleanup = 0;
    }
    unsigned *f = request;
    if (!f) return;
    int result = do_io(f);
    // Keep the request pending while servicing Ethernet and console traffic.
    if (result == -M_EAGAIN && (f[0] == M_SYS_HTTP_RECV || f[0] == M_SYS_HTTP_SEND))
        return;
    unsigned key = app_lock();
    f[0] = (unsigned)result;
    request = 0;
    task_resume_user();
    app_unlock(key);
}

static void put(const char *s) { while (*s) uart_write(*s++); }

static void decimal(unsigned n) {
    if (n >= 10) decimal(n / 10);
    uart_write('0' + n % 10);
}

static int same(const char *s, const char *t) {
    while (*s && *s == *t) { ++s; ++t; }
    return *s == *t;
}

static void report(void) {
    unsigned key = app_lock();
    unsigned pid = last_pid, reason = last_reason;
    int code = last_result;
    app_unlock(key);
    if (!pid) { put("no completed program\n"); return; }
    put("["); decimal(pid); put("] ");
    if (reason == USER_KILLED) put("killed");
    else if (reason == USER_FAULT) {
        put("fault CFSR=0x");
        for (int i = 28; i >= 0; i -= 4)
            uart_write("0123456789abcdef"[((unsigned)code >> i) & 15]);
    } else {
        put("exit ");
        if (code < 0) uart_write('-');
        decimal(code < 0 ? 0u - (unsigned)code : (unsigned)code);
    }
    uart_write('\n');
}

static void run(const char *path, int background, int web) {
    if (user_pid()) { put("run: user slot busy\n"); return; }
    if (upload_active()) { put("run: upload in progress\n"); return; }
#ifdef XIAO
    // S140 intercepts some SVC numbers before they reach our vector table.
    if (s140_status() != S140_OFF || VTOR != 0x27000) {
        put("run: use ble off first\n");
        return;
    }
#endif
    user_service(); // reaping an earlier process closes all its descriptors
    const unsigned char *image = web ? httpd_begin : image_buffer;
    int size = web ? (int)((unsigned)httpd_end - (unsigned)httpd_begin)
                   : vfs_fetch(path, image_buffer, sizeof image_buffer);
    if (size < 0) {
        if (size == -M_ENOENT) put("run: not found\n");
        else if (size == -M_ENODEV) put("run: flash not mounted\n");
        else { put("run: VFS error "); decimal((unsigned)-size); uart_write('\n'); }
        return;
    }
    unsigned entry;
    if (elf_load(image, (unsigned)size, (unsigned char *)ELF_CODE_BASE,
                 (unsigned char *)ELF_DATA_BASE, &entry)) {
        put("run: invalid ARM executable\n");
        return;
    }
    for (unsigned *p = (unsigned *)USER_STACK_LOW; p < (unsigned *)USER_STACK_TOP;) *p++ = 0;
    if (!protect()) { put("run: MPU unavailable\n"); return; }
    unsigned pid = task_spawn(TASK_USER, entry);
    if (!pid) { unprotect(); put("job table full\n"); return; }
    if (web) {
        httpd_pid = pid;
        net_listen(1);
    }
    if (background) {
        put("["); decimal(pid); put("] "); put(path); uart_write('\n');
        return;
    }
    while (user_pid()) {
        int byte = board_read();
        if (byte == 3 || byte == -3) task_kill(pid);
        else if (byte == -1) task_sleep(1);
    }
    user_service();
    report();
}

static void web_command(const char *args) {
    user_service();
    if (same(args, "stop")) {
        if (httpd_pid) {
            task_kill(httpd_pid);
            user_service();
        }
        put("web: stopped\n");
        return;
    }
    if (same(args, "start")) {
        if (!httpd_pid) run("httpd", 1, 1);
        if (!httpd_pid) return;
    } else if (*args && !same(args, "status")) {
        put("usage: web start|status|stop\n");
        return;
    }
    if (httpd_pid) {
        put("web: running http://192.168.7.2/ pid ");
        decimal(httpd_pid);
    } else put("web: off");
#ifdef XIAO
    put(" ecm "); decimal(usb_network_state());
#endif
    put(" rx "); decimal(net_stats.rx); put(" tx "); decimal(net_stats.tx);
    put(" dhcp "); decimal(net_stats.dhcp); put(" arp "); decimal(net_stats.arp);
    put(" ping "); decimal(net_stats.ping); put(" syn "); decimal(net_stats.syn);
    put(" requests "); decimal(net_stats.requests);
    put(" retries "); decimal(net_stats.retries); uart_write('\n');
}

int process_command(const char *cmd, const char *args) {
    if (same(cmd, "web")) { web_command(args); return 1; }
    if (same(cmd, "last")) {
        if (*args) put("usage: last\n");
        else report();
        return 1;
    }
    if (same(cmd, "ble") && user_pid() &&
        (same(args, "on") || same(args, "on trace"))) {
        put("ble: stop user job first\n");
        return 1;
    }
    int explicit = same(cmd, "run");
    if (!explicit && *cmd != '/' && !(cmd[0] == '.' && cmd[1] == '/')) return 0;
    const char *name = explicit ? args : cmd;
    if (name[0] == '.' && name[1] == '/') name += 2;
    char path[M_PATH_MAX + 1];
    unsigned used = 0;
    if (*name != '/') {
        const char *prefix = "/bin/";
        while (*prefix) path[used++] = *prefix++;
    }
    unsigned start = used;
    while (*name && *name != ' ' && *name != '&' && used < M_PATH_MAX)
        path[used++] = *name++;
    path[used] = 0;
    if (!explicit && !*name) name = args;
    while (*name == ' ') ++name;
    if (used == start || (*name && !same(name, "&")) || (!explicit && *args && name != args)) {
        put("usage: run PATH [&]\n");
    } else run(path, *name == '&', 0);
    return 1;
}

// The built-in HTTP daemon never consumes console input. Other user jobs
// own their descriptors until they exit.
int guest_console_free(void) {
    user_service();
    return !user_pid() || user_pid() == httpd_pid;
}
