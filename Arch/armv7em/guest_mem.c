// 0411 split I&D. Code fetches use flash directly. Each guest has its own
// 64 KiB data map. Untouched pages read as zero and fork shares dirty pages.
#include "guest.h"
#include "upload.h"

struct session *bsd;
struct process *cur;

// While the guest shell owns stdin, no upload or native exec can use the
// staging area. The remaining pages are reserved separately by kernel.ld.
static byte extra[NPAGES * PAGE - UPLOAD_LIMIT] __attribute__((section(".guest")));
static byte *page_ptr(unsigned id) {
    unsigned at = (id - 1) * PAGE;
    return at < UPLOAD_LIMIT ? image_buffer + at : extra + (at - UPLOAD_LIMIT);
}

static byte *write_ptr(unsigned addr) {
    byte *slot = &cur->page[addr / PAGE];
    unsigned prev = *slot;
    if (prev && bsd->refs[prev] == 1) return page_ptr(prev) + addr % PAGE;
    unsigned id = 1;
    while (id <= NPAGES && bsd->refs[id]) ++id;
    if (id > NPAGES) { bsd->fault = M_ENOMEM; return 0; }
    byte *dst = page_ptr(id);
    const byte *src = prev ? page_ptr(prev) : 0;
    for (unsigned j = 0; j < PAGE; ++j) dst[j] = src ? src[j] : 0;
    if (prev) { --bsd->refs[prev]; ++bsd->copies; }
    bsd->refs[id] = 1;
    *slot = (byte)id;
    if (++bsd->used > bsd->peak) bsd->peak = bsd->used;
    return dst + addr % PAGE;
}

unsigned pdp_faulted(void) { return bsd->fault; }
unsigned pdp_load(unsigned addr, unsigned kind) {
    if (addr > 65535 || (addr & kind & 1)) { bsd->fault = M_EFAULT; return 0; }
    const byte *p;
    if (kind & 2) {
        if (addr + (kind & 1) >= cur->textlen) { bsd->fault = M_EFAULT; return 0; }
        p = cur->image->file + 16 + addr;
    } else {
        unsigned id = cur->page[addr / PAGE];
        if (!id) return 0;
        p = page_ptr(id) + addr % PAGE;
    }
    return p[0] | ((kind & 1) ? (unsigned)p[1] << 8 : 0);
}

void pdp_store(unsigned addr, unsigned value, unsigned kind) {
    if (addr > 65535 || kind > 1 || (addr & kind & 1)) { bsd->fault = M_EFAULT; return; }
    byte *p = write_ptr(addr);
    if (!p) return;
    p[0] = (byte)value;
    if (kind & 1) p[1] = (byte)(value >> 8);
}

int guest_copyin(unsigned addr, void *out, unsigned n) {
    if (addr > 65536 || n > 65536 - addr) return -M_EFAULT;
    for (unsigned i = 0; i < n; ++i) ((byte *)out)[i] = (byte)pdp_load(addr+i, 0);
    return 0;
}

int guest_copyout(unsigned addr, const void *src, unsigned n) {
    if (addr > 65536 || n > 65536 - addr) return -M_EFAULT;
    for (unsigned i = 0; i < n; ++i) {
        pdp_store(addr+i, ((const byte *)src)[i], 0);
        if (bsd->fault) return -M_ENOMEM;
    }
    return 0;
}

int guest_string(char *s, unsigned max, unsigned addr) {
    for (unsigned i = 0; i < max; ++i) {
        if (addr+i > 65535) return -M_EFAULT;
        s[i] = (char)pdp_load(addr+i, 0);
        if (!s[i]) return 0;
    }
    return -M_ENAMETOOLONG;
}

void guest_drop_memory(void) {
    for (unsigned i = 0; i < 256; ++i) {
        unsigned id = cur->page[i];
        if (id && !--bsd->refs[id]) --bsd->used;
        cur->page[i] = 0;
    }
}

void guest_fork_memory(void) {
    for (unsigned i = 0; i < 256; ++i)
        if (cur->page[i]) ++bsd->refs[cur->page[i]];
}

int guest_arg(struct args *args, const char *s) {
    if (args->n == ARGS) return -1;
    args->offsets[args->n++] = (word)args->used;
    do {
        if (args->used == STRINGS) return -1;
        args->data[args->used++] = *s;
    } while (*s++);
    return 0;
}

static unsigned little(const byte *p) { return p[0] | (unsigned)p[1] << 8; }

int guest_exec(const struct pdp_image *image, const struct args *args) {
    if (!image) return -M_ENOENT;
    const byte *p = image->file;
    if (image->size < 16 || little(p) != 0411 || little(p+14) != 1) return -M_ENOEXEC;
    unsigned text = little(p+2), data = little(p+4), end = data + little(p+6), pc = little(p+10);
    unsigned strings = (65534 - args->used) & ~1u;
    unsigned sp = strings - (args->n + 3) * 2;
    if (text+data+16 > image->size || (pc & 1) || pc >= text || end >= sp) return -M_ENOEXEC;
    // Check capacity before discarding the old process, including its stack.
    unsigned pages = NPAGES - bsd->used;
    for (unsigned i = 0; i < 256; ++i)
        if (cur->page[i] && bsd->refs[cur->page[i]] == 1) ++pages;
    if ((data+255)/256 + (65536-sp+255)/256 > pages) return -M_ENOMEM;
    guest_drop_memory();
    for (unsigned i = 0; i < FDS; ++i)
        if (cur->cloexec & (1u << i)) guest_io_close(cur, i);
    cur->cloexec = 0;
    for (unsigned i = 1; i <= 31; ++i)
        if (cur->actions[i].handler != 1) cur->actions[i] = (struct action){0};
    cur->trampoline = 0;
    cur->image = image;
    cur->textlen = text;
    cur->brk = end;
    for (unsigned i = 0; i < 34; ++i) cur->r[i] = 0;
    cur->r[6] = (word)sp;
    cur->r[7] = (word)pc;
    guest_copyout(0, p+16+text, data);
    guest_copyout(strings, args->data, args->used);
    pdp_store(sp, args->argc, 1);
    // argc, argv[], NULL, envp[], NULL. The gaps are already zero-filled.
    for (unsigned i = 0; i < args->n; ++i)
        pdp_store(sp + 2*(i+1+(i >= args->argc)), strings + args->offsets[i], 1);
    ++bsd->execs;
    return 0;
}
