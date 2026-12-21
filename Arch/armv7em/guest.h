// 2.11BSD user-mode compatibility. All state is owned by the console thread.
#pragma once
#include "pdp.h"
#include "mabi.h"
typedef unsigned char byte;
typedef uint16_t word;
enum {
    PAGE = 256, NPAGES = 144, PROCS = 6, FDS = 20, OBJECTS = 20,
    PIPES = 3, PIPE_SIZE = 256, ARGS = 40, STRINGS = 1024,
    UNUSED = 0, RUNNING, ZOMBIE
};
enum { TTY = 1, FILE_NODE, DIRECTORY, PIPE_IN, PIPE_OUT, ROM };
struct object {
    unsigned refs, type, offset, size, id, flags;
    char name[64];
};
struct action { word handler, hi, lo, flags; };
struct process {
    word r[34]; // r0..r5, SP, PC, condition codes, FP11 state
    unsigned state, pid, parent, status, brk, calls, textlen;
    const struct pdp_image *image;
    byte page[256]; // zero is the shared read-only zero page
    byte fd[FDS]; // one-based indices into the session's open files
    unsigned cloexec, pending, mask, signals, trampoline;
    struct action actions[32];
    char cwd[64];
};
struct channel { unsigned head, tail; byte bytes[PIPE_SIZE]; };
struct session {
    struct process proc[PROCS];
    struct object objects[OBJECTS];
    struct channel pipe[PIPES];
    byte refs[NPAGES+1];
    unsigned peak, used, copies, forks, execs, trap, fault, pid, debug;
    byte line[160], ahead[256];
    unsigned head, tail;
    unsigned typed, available, pos, skip_lf, eof;
};
struct args {
    char data[STRINGS];
    word offsets[ARGS];
    unsigned argc, n, used;
};
extern struct session *bsd;
extern struct process *cur;
void guest_drop_memory(void);
void guest_fork_memory(void);
int guest_exec(const struct pdp_image *image, const struct args *args);
int guest_copyin(unsigned addr, void *out, unsigned count);
int guest_copyout(unsigned addr, const void *src, unsigned count);
int guest_string(char *buf, unsigned max, unsigned addr);
int guest_arg(struct args *args, const char *s);
int guest_sigaction(unsigned trampoline, unsigned sig, unsigned set, unsigned old);
int guest_sigreturn(unsigned addr);
void guest_signal(void);
int guest_trap(unsigned code);
void guest_exit(struct process *p, unsigned status);
void guest_put(const char *s);
void guest_decimal(unsigned n);
int guest_equal(const char *s, const char *t);
const struct pdp_image *guest_find(const char *path);
void guest_io_init(void);
void guest_io_close(struct process *p, unsigned fd);
int guest_io(unsigned code, unsigned a, unsigned b, unsigned c, unsigned d);
enum { WAIT_IO = -1000, RESTORED = -1001 };
