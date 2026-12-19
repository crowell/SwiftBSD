// Shared with switch.S. Architecture hooks are implemented in assembly.
typedef unsigned long long word;
typedef struct {
    word x0, x1, x2, x3, x4, x5, x6, x7, x8, x9, x10, x11, x12, x13, x14, x15;
    word x16, x17, x18, x19, x20, x21, x22, x23, x24, x25, x26, x27, x28, x29, x30;
    word sp, pc, pstate, tls, fpcr, fpsr, far;
    word vectors[64];
} UserFrame;

// Read-only CPU identification for hw.model. Keep the register access
// here and decode the returned words in Swift on the boot CPU.
#ifdef __x86_64__
typedef struct { unsigned int a, b, c, d; } CPUWords;
static inline CPUWords cpu_extended_leaf(unsigned int leaf) {
    CPUWords out;
    __asm__ volatile("cpuid"
        : "=a"(out.a), "=b"(out.b), "=c"(out.c), "=d"(out.d)
        : "0"(leaf), "2"(0));
    return out;
}
#elif defined(__aarch64__)
static inline unsigned int cpu_midr(void) {
    word value;
    __asm__ volatile("mrs %0, midr_el1" : "=r"(value));
    return (unsigned int)value;
}
#endif

void uart_write(unsigned char byte);
void power_off(void) __attribute__((noreturn));
void enable_mmu(word table);
void flush_tlb(void);
void flush_page(word user, word alias);
#ifdef __aarch64__
void clean_code(word address, word length);
word arm64_has_bti(void);
word arm64_has_crc32(void);
unsigned int arm64_crc32_words(unsigned int seed, word a, word b, word c, word d);
#endif
void sync_code(void);
void memory_fence(void);
word guest_address(void);
word guest_size(void);
word writable_start(void);
word kernel_image_size(void);
word kernel_identity(void);
word run_user(UserFrame *frame);
#ifdef __aarch64__
word native_random(void) __asm__("cpu_random");
#else
word cpu_random(void);
#endif
unsigned char uart_read(void);
#ifdef __x86_64__
void initialize_user(void);
word firmware_memory(void);
word firmware_console(void);
int x86_keyboard_poll(void);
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

// Bootstrap CPU owns the queues. One outstanding call per secondary.
// Successful startup returns the number of online CPUs including CPU 0.
typedef word (*smp_work)(word, word, word, word);
word smp_start(void);
void smp_submit(word cpu, smp_work work, word a, word b, word c, word d);
word smp_join(word cpu);
word smp_cpu_id(void);
// Giant ticket operations. CPU-local translation leases use Swift atomics.
word smp_ticket_take(word lock);
void smp_ticket_drop(word lock, word ticket);
word smp_ticket_tail(word lock);
void smp_relax(void);
// Scheduler sleep and wake for a registered secondary. One outstanding
// notification per CPU, serialized by Giant.
void smp_park(word cpu);
void smp_prepare_idle(word peers);
void smp_kick(word cpu);
// Zero for a stack belonging to another CPU. Call on the normal kernel
// stack, never on an exception/interrupt stack.
word smp_stack_remaining(word cpu);
// Publish a permanent supervisor stack for the next and all later jobs.
void smp_install_stack(word cpu, word bottom, word top);
#if defined(__x86_64__)
word smp_idle_fault_test(word, word, word, word);
#endif
word smp_user_init(word cpu, word, word, word);
// The caller must install the complete translation root before user entry
// and restore it before publishing a completed job.
word smp_vm_root(void);
void smp_vm_switch(word root);
word smp_user_run(word frame, word cpu);
word smp_user_retry(word frame, word cpu);

// Polled, legacy virtio. The queue indices are 16-bit DMA fields.
unsigned short virtio_acquire(word address);
void virtio_release(word address, unsigned short value);
void virtio_fence(void);
void virtio_pause(void);
unsigned char virtio_read8(unsigned int reg);
unsigned int virtio_read32(unsigned int reg);
void virtio_write32(unsigned int reg, unsigned int value);
#ifdef __x86_64__
unsigned int x86_tcg_features(void);
unsigned int storage_read32(word address);
void storage_write32(word address, unsigned int value);
unsigned short virtio_read16(unsigned int reg);
void virtio_write16(unsigned int reg, unsigned short value);
void virtio_write8(unsigned int reg, unsigned char value);
#endif

#include "display.h"

#if defined(DRIVER_CHECKS) || defined(INTEL_DRIVERS)
#include "../Drivers/SwiftBSDDrivers.h"
#ifdef __x86_64__
unsigned int x86_pci_selector(void);
unsigned int x86_pci_read(unsigned int selector);
void x86_pci_restore(unsigned int saved);
#endif
#endif
