// 2.11BSD file descriptions are shared by dup and fork. A native VFS
// descriptor belongs to the last reference, never to a particular PID.
#include "guest.h"
#include "platform.h"
#include "vfs.h"
#include "flashfs.h"

enum { APPEND = 8, CREATE = 0x200, TRUNCATE = 0x400, EXCLUSIVE = 0x800 };
enum { ENOTTY_211 = 25, ESPIPE_211 = 29, EPIPE_211 = 32 };

static unsigned length(const char *s) {
    unsigned n = 0;
    while (s[n]) ++n;
    return n;
}
static void copy(char *dst, const char *s) {
    do *dst++ = *s; while (*s++);
}
static int starts(const char *s, const char *prefix) {
    while (*prefix) if (*s++ != *prefix++) return 0;
    return 1;
}

static int pathname(unsigned addr, char *out) {
    char raw[64];
    int rc = guest_string(raw, sizeof raw, addr);
    if (rc) return rc;
    if (!raw[0]) return -M_ENOENT;
    copy(out, raw[0] == '/' ? "/" : cur->cwd);
    unsigned n = length(out);
    for (const char *p = raw; *p;) {
        if (*p == '/') { ++p; continue; }
        const char *s = p;
        while (*p && *p != '/') ++p;
        unsigned len = (unsigned)(p - s);
        if (len == 1 && s[0] == '.') continue;
        if (len == 2 && s[0] == '.' && s[1] == '.') {
            while (n > 1 && out[--n] != '/') {}
            continue;
        }
        if (n + (n != 1) + len > M_PATH_MAX) return -M_ENAMETOOLONG;
        if (n != 1) out[n++] = '/';
        while (s < p) out[n++] = *s++;
    }
    out[n] = 0;
    return 0;
}

static struct object *get(unsigned fd) {
    if (fd >= FDS || !cur->fd[fd]) return 0;
    return &bsd->objects[cur->fd[fd]-1];
}
static int vacant(unsigned min) {
    for (unsigned i = min; i < FDS; ++i) if (!cur->fd[i]) return (int)i;
    return -M_EMFILE;
}
static int allocate(unsigned type) {
    int fd = vacant(0);
    if (fd < 0) return fd;
    for (unsigned i = 0; i < OBJECTS; ++i) {
        struct object *o = &bsd->objects[i];
        if (o->refs) continue;
        o->refs = 1;
        o->type = type;
        o->flags = type == TTY ? 2 : type == PIPE_OUT;
        o->offset = o->size = o->id = 0;
        o->name[0] = 0;
        cur->fd[fd] = (byte)(i+1);
        return fd;
    }
    return -M_EMFILE;
}
void guest_io_init(void) {
    copy(cur->cwd, "/");
    for (int i = 0; i < 3; ++i) {
        int fd = allocate(TTY);
        if (fd >= 0) copy(get(fd)->name, "/dev/tty");
    }
}
void guest_io_close(struct process *p, unsigned fd) {
    if (fd >= FDS || !p->fd[fd]) return;
    struct object *o = &bsd->objects[p->fd[fd]-1];
    p->fd[fd] = 0;
    p->cloexec &= ~(1u << fd);
    if (!--o->refs && o->type == FILE_NODE) vfs_close(o->id);
}
static int duplicate(unsigned from, int to) {
    struct object *o = get(from);
    if (!o || to >= FDS) return -M_EBADF;
    if (to < 0 || (unsigned)to == from) return to;
    guest_io_close(cur, (unsigned)to);
    cur->fd[to] = cur->fd[from];
    ++o->refs;
    return to;
}
static int live(unsigned id, unsigned type) {
    for (unsigned i = 0; i < OBJECTS; ++i) {
        struct object *o = &bsd->objects[i];
        if (o->refs && o->id == id && o->type == type) return 1;
    }
    return 0;
}
static int channel(void) {
    unsigned id = 0;
    while (id < PIPES && (live(id, PIPE_IN) || live(id, PIPE_OUT))) ++id;
    if (id == PIPES) return -M_EMFILE;
    int a = allocate(PIPE_IN);
    if (a < 0) return a;
    int b = allocate(PIPE_OUT);
    if (b < 0) { guest_io_close(cur, a); return b; }
    bsd->pipe[id].tail = bsd->pipe[id].head = 0;
    get(a)->id = get(b)->id = id;
    cur->r[1] = (word)b;
    return a;
}

static const char *const dirs[] = {
    "/", "/bin", "/tmp", "/dev", "/usr", "/usr/bin", "/usr/ucb", "/proc", "/flash", "/dev/led", 0
};
static const char *const devices[] = {
    "console", "tty", "null", "zero", "imu0", "audio0", "gyro0", "accel0", "led", 0
};
static int isdir(const char *path) {
    for (unsigned i = 0; dirs[i]; ++i) if (guest_equal(path, dirs[i])) return 1;
    return 0;
}

static int ram_size(const char *path) {
    struct m_file files[M_FILE_COUNT];
    for (unsigned i = 0; i < M_FILE_COUNT; ++i) files[i].path[0] = 0;
    vfs_snapshot(files);
    for (unsigned i = 0; i < M_FILE_COUNT; ++i)
        if (guest_equal((const char *)files[i].path, path)) return (int)files[i].size;
    return -M_ENOENT;
}
static int metadata(const char *path, unsigned *size) {
    *size = 0;
    if (isdir(path)) { *size = 512; return DIRECTORY; }
    if (guest_equal(path, "/dev/tty") || guest_equal(path, "/dev/console")) return TTY;
    const struct pdp_image *image = guest_find(path);
    if (image) { *size = image->size; return ROM; }
    int n;
    if (starts(path, "/tmp/") || starts(path, "/bin/")) n = ram_size(path);
    else if (starts(path, "/flash/")) n = fs_size(path+7);
    else if (starts(path, "/dev/")) {
        // Stat, access and readdir must not trigger sensor sampling.
        if (guest_equal(path, "/dev/led/red")) return FILE_NODE;
        for (unsigned i = 0; devices[i]; ++i)
            if (guest_equal(path+5, devices[i])) return FILE_NODE;
        return -M_ENOENT;
    } else if (starts(path, "/proc/")) {
        int f = vfs_open(path, M_O_RDONLY);
        if (f < 0) return f;
        vfs_close(f);
        return FILE_NODE;
    } else return -M_ENOENT;
    if (n < 0) return n;
    *size = (unsigned)n;
    return FILE_NODE;
}

static int open_path(const char *path, unsigned flags) {
    unsigned size;
    int kind = metadata(path, &size);
    int writing = flags & 3;
    if (writing == 3) return -M_EINVAL;
    if (kind < 0) {
        if (kind != -M_ENOENT || !(flags & CREATE) || !starts(path, "/tmp/")) return kind;
        kind = FILE_NODE;
    } else if ((flags & (CREATE | EXCLUSIVE)) == (CREATE | EXCLUSIVE)) return -M_EEXIST;
    if (writing && kind == DIRECTORY) return -M_EISDIR;
    if (writing && kind == ROM) return -M_EROFS;
    int fd = allocate((unsigned)kind);
    if (fd < 0) return fd;
    struct object *o = get(fd);
    copy(o->name, path);
    o->size = size;
    o->flags = flags & (3 | APPEND);
    if (kind == FILE_NODE) {
        int truncate = writing && (flags & TRUNCATE);
        int mode = writing ? (truncate ? M_O_TRUNC : M_O_APPEND) : M_O_RDONLY;
        int native = starts(path, "/tmp/") ? vfs_open_tmp(path, truncate) : vfs_open(path, mode);
        if (native < 0) { o->type = 0; guest_io_close(cur, fd); return native; }
        o->id = (unsigned)native;
        if (truncate) o->size = 0;
    }
    return fd;
}

static unsigned ino(const char *path) {
    unsigned n = 2;
    while (*path) n = 33*n + (byte)*path++;
    return 2 + n % 65534;
}
static int statout(unsigned addr, unsigned type, const char *path, unsigned size) {
    // PDP-11 longs have the most significant 16-bit word first.
    word s[26] = {0};
    s[0] = 1;
    s[1] = (word)ino(path);
    s[2] = type == DIRECTORY ? 0040755 : type == ROM ? 0100555 :
           type == TTY || starts(path, "/dev/") ? 0020666 :
           type == PIPE_IN || type == PIPE_OUT ? 0010600 : 0100644;
    s[3] = type == DIRECTORY ? 2 : 1;
    s[7] = (word)(size >> 16);
    s[8] = (word)size;
    s[19] = 1024;
    s[21] = (word)((size+511)/512);
    return guest_copyout(addr, s, sizeof s);
}

// Generate one 512-byte directory block at a time. Each final record
// occupies the entire remainder of that block.
static int directory(struct object *o, unsigned addr, unsigned n) {
    static const char *const root[] = {"bin","dev","tmp","usr","proc","flash",0};
    static const char *const usr[] = {"bin","ucb",0}, *const proc[] = {"uptime",0};
    static const char *const led[] = {"red",0}, *const empty[] = {0};
    const char *path = o->name;
    const char *const *list = guest_equal(path, "/") ? root : guest_equal(path, "/dev") ? devices :
        guest_equal(path, "/usr") ? usr : guest_equal(path, "/proc") ? proc :
        guest_equal(path, "/dev/led") ? led : empty;
    int tmp = guest_equal(path, "/tmp");
    int bin = guest_equal(path, "/bin") || guest_equal(path, "/usr/bin") || guest_equal(path, "/usr/ucb");
    struct m_file files[M_FILE_COUNT];
    if (tmp) {
        for (unsigned i = 0; i < M_FILE_COUNT; ++i) files[i].path[0] = 0;
        vfs_snapshot(files);
    }
    word block[256] = {0};
    unsigned pos = 0, page = 0, prev = 0;
    for (unsigned i = 0;; ++i) {
        const char *name;
        if (i < 2) name = i ? ".." : ".";
        else if (bin) name = pdp_images[i-2].name;
        else if (tmp) {
            if (i-2 == M_FILE_COUNT) break;
            name = (char *)files[i-2].path;
            if (!starts(name, "/tmp/")) continue;
            name += 5;
        } else name = list[i-2];
        if (!name) break;
        unsigned len = length(name), words = (6 + len + 1 + 3) / 4 * 2;
        if (len > M_PATH_MAX) return -M_ENAMETOOLONG;
        if (pos + words > 256) {
            if (page == o->offset/512) break;
            ++page;
            pos = 0;
            for (unsigned j = 0; j < 256; ++j) block[j] = 0;
        }
        if (pos) block[prev+1] = (word)((pos-prev)*2);
        prev = pos;
        char full[80];
        copy(full, path);
        if (i == 1) {
            unsigned end = length(full);
            while (end > 1 && full[--end] != '/') {}
            full[end] = 0;
        } else if (i >= 2) {
            if (full[1]) copy(full+length(full), "/");
            copy(full+length(full), name);
        }
        block[pos] = (word)ino(full);
        block[pos+1] = (word)(512-pos*2);
        block[pos+2] = (word)len;
        copy((char *)(block+pos+3), name);
        pos += words;
    }
    if (page < o->offset/512) return 0;
    unsigned at = o->offset % 512;
    if (n > 512-at) n = 512-at;
    int rc = guest_copyout(addr, (byte *)block+at, n);
    return rc ? rc : (int)n;
}

static int transfer(struct object *o, unsigned addr, unsigned n, int write) {
    unsigned access = o->flags & 3;
    if ((write && access == 0) || (!write && access == 1)) return -M_EBADF;
    if (!n) return 0;
    if (addr > 65535 || n > 65536 - addr) return -M_EFAULT;
    if (n > 32767) n = 32767;
    if (o->type == TTY) {
        if (write) {
            for (unsigned i = 0; i < n; ++i) uart_write((byte)pdp_load(addr+i, 0));
        } else {
            unsigned avail = bsd->available - bsd->pos;
            if (!avail) {
                if (!bsd->eof) return WAIT_IO;
                bsd->eof = 0;
                return 0;
            }
            if (n > avail) n = avail;
            int rc = guest_copyout(addr, bsd->line+bsd->pos, n);
            if (rc) return rc;
            bsd->pos += n;
        }
        return (int)n;
    }
    if (o->type == PIPE_IN || o->type == PIPE_OUT) {
        struct channel *q = &bsd->pipe[o->id];
        unsigned avail = q->head - q->tail;
        if (write) {
            if (!live(o->id, PIPE_IN)) return -EPIPE_211;
            if (avail == PIPE_SIZE) return WAIT_IO;
            if (n > PIPE_SIZE-avail) n = PIPE_SIZE-avail;
            for (unsigned i = 0; i < n; ++i) q->bytes[q->head++ % PIPE_SIZE] = pdp_load(addr+i, 0);
        } else {
            if (!avail) return live(o->id, PIPE_OUT) ? WAIT_IO : 0;
            if (n > avail) n = avail;
            for (unsigned i = 0; i < n; ++i) pdp_store(addr+i, q->bytes[q->tail++ % PIPE_SIZE], 0);
        }
        return (int)n;
    }
    int result;
    if (o->type == DIRECTORY) {
        result = directory(o, addr, n);
    } else if (o->type == ROM) {
        const struct pdp_image *im = guest_find(o->name);
        if (!im || o->offset >= im->size) return 0;
        if (n > im->size-o->offset) n = im->size-o->offset;
        int rc = guest_copyout(addr, im->file + o->offset, n);
        result = rc ? rc : (int)n;
    } else {
        if (write && (o->flags & APPEND) && starts(o->name, "/tmp/")) {
            int size = vfs_size_tmp(o->id);
            if (size < 0) return size;
            int rc = vfs_seek_tmp(o->id, (unsigned)size);
            if (rc) return rc;
            o->offset = (unsigned)size;
        }
        byte bytes[M_IO_MAX];
        unsigned done = 0;
        while (done < n) {
            unsigned len = n-done > sizeof bytes ? sizeof bytes : n-done;
            if (write && guest_copyin(addr+done, bytes, len)) return -M_EFAULT;
            int rc = write ? vfs_write(o->id, bytes, len) : vfs_read(o->id, bytes, len);
            if (rc < 0) { if (!done) return rc; break; }
            if (!write && guest_copyout(addr+done, bytes, rc)) return -M_ENOMEM;
            done += rc;
            if ((unsigned)rc < len || starts(o->name, "/dev/")) break;
        }
        result = (int)done;
    }
    if (result > 0) {
        o->offset += result;
        if (write && o->offset > o->size) o->size = o->offset;
    }
    return result;
}

static int seek(struct object *o, unsigned offset, unsigned how) {
    if (o->type == TTY || o->type == PIPE_IN || o->type == PIPE_OUT) return -ESPIPE_211;
    int tmp = o->type == FILE_NODE && starts(o->name, "/tmp/");
    if (tmp && how == 2) {
        int size = vfs_size_tmp(o->id);
        if (size < 0) return size;
        o->size = (unsigned)size;
    }
    if (how == 1) offset += o->offset;
    else if (how == 2) offset += o->size;
    else if (how) return -M_EINVAL;
    if (offset > 0x7fffffffu) return -M_EINVAL;
    if (tmp) {
        int rc = vfs_seek_tmp(o->id, offset);
        if (rc) return rc;
    } else if (o->type == FILE_NODE && offset != o->offset) {
        if ((o->flags & 3) || starts(o->name, "/dev/") || offset > o->size) return -ESPIPE_211;
        int fd = vfs_open(o->name, M_O_RDONLY);
        if (fd < 0) return fd;
        unsigned at = 0;
        byte bytes[M_IO_MAX];
        while (at < offset) {
            int n = vfs_read(fd, bytes, offset-at > M_IO_MAX ? M_IO_MAX : offset-at);
            if (n <= 0) { vfs_close(fd); return -M_EIO; }
            at += n;
        }
        vfs_close(o->id);
        o->id = (unsigned)fd;
    }
    o->offset = offset;
    cur->r[1] = (word)offset;
    return (int)(offset >> 16);
}

int guest_io(unsigned code, unsigned a, unsigned b, unsigned c, unsigned d) {
    switch (code) {
    case 5: case 8: case 10: case 12: case 33: case 38: case 40: {
        char path[64];
        int rc = pathname(a, path);
        if (rc) return rc;
        if (code == 5 || code == 8) return open_path(path, code == 5 ? b : 1 | TRUNCATE | CREATE);
        if (code == 10) return vfs_remove_tmp(path);
        unsigned size;
        int type = metadata(path, &size);
        if (type < 0) return type;
        if (code == 12) {
            if (type != DIRECTORY) return -M_ENOTDIR;
            copy(cur->cwd, path);
            return 0;
        }
        if (code == 33) {
            if ((b & 1) && type != DIRECTORY && type != ROM) return -M_EACCES;
            if ((b & 2) && !starts(path, "/tmp/") && !guest_equal(path, "/tmp") &&
                !guest_equal(path, "/dev/led/red") && !guest_equal(path, "/dev/null") &&
                !guest_equal(path, "/dev/zero") && type != TTY) return -M_EACCES;
            return 0;
        }
        return statout(b, type, path, size);
    }
    case 42: return channel();
    }
    struct object *o = get(a);
    switch (code) {
    case 3: case 4: case 6: case 19: case 41: case 54:
    case 62: case 90: case 92: case 120: case 121:
        if (!o) return -M_EBADF;
        break;
    default: return -M_ENOSYS;
    }
    switch (code) {
    case 3: case 4: return transfer(o, b, c, code == 4);
    case 6: guest_io_close(cur, a); return 0;
    case 19: return seek(o, (b << 16) | c, d);
    case 41: return duplicate(a, vacant(0));
    case 54:
        if (c == 0x6601) { cur->cloexec |= 1u << a; return 0; }
        if (c == 0x6602) { cur->cloexec &= ~(1u << a); return 0; }
        if (o->type != TTY) return -ENOTTY_211;
        if (c == 0x7468) {
            const word win[] = {24,80,0,0};
            return guest_copyout(d, win, sizeof win);
        }
        if (c == 0x7408) {
            const byte term[] = {13,13,127,21,24,0};
            return guest_copyout(d, term, sizeof term);
        }
        if (c == 0x7477) { pdp_store(d, 1, 1); return 0; }
        return -ENOTTY_211;
    case 62:
        if (o->type == FILE_NODE && starts(o->name, "/tmp/")) {
            int size = vfs_size_tmp(o->id);
            if (size < 0) return size;
            o->size = (unsigned)size;
        }
        return statout(b, o->type, o->name, o->size);
    case 90: return duplicate(a, (int)b);
    case 92:
        if (!b) return duplicate(a, vacant(c));
        if (b == 1) return (cur->cloexec >> a) & 1;
        if (b == 2) {
            cur->cloexec = (cur->cloexec & ~(1u << a)) | ((c & 1u) << a);
            return 0;
        }
        if (b == 3) return o->flags & (3 | APPEND);
        return -M_EINVAL;
    case 120: case 121: {
        if (c > 16 || b + c*4 > 65536) return -M_EINVAL;
        unsigned done = 0;
        for (unsigned i = 0; i < c; ++i) {
            unsigned addr = pdp_load(b+i*4, 1), size = pdp_load(b+i*4+2, 1);
            if (size > 32767-done) return -M_EINVAL;
            int n = transfer(o, addr, size, code == 121);
            if (n < 0) return done ? (int)done : n;
            done += n;
            if ((unsigned)n != size) break;
        }
        return (int)done;
    }
    }
    return -M_ENOSYS;
}
