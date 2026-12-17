// Shared with switch.S. C declarations only, all implementation is assembly.
typedef unsigned long long word;
typedef struct {
    word x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15;
    word x16, x17, x18, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30;
    word sp, pc, pstate, tls, fpcr, fpsr, far;
    word vectors[64];
} UserFrame;

void uart_write(unsigned char byte);
void power_off(void) __attribute__((noreturn));
void enable_mmu(word table);
void flush_tlb(void);
#ifdef __aarch64__
void clean_code(word address, word length);
#endif
void sync_code(void);
word guest_address(void);
word guest_size(void);
word writable_start(void);
word run_user(UserFrame *frame);
word cpu_random(void);
unsigned char uart_read(void);
#ifdef __x86_64__
void initialize_user(void);
#endif
word world_address(void);
word world_size(void);
word clock_ticks(void);
word clock_frequency(void);
word clock_rtc(void);
unsigned char uart_ready(void);
word clock_wait(word deadline);
word trampoline_address(void);
word trampoline_length(void);
word enable_preemption(void);
