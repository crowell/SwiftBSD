// Standalone QEMU probe. Use the normal EFI handoff and SMP code, with
// only the supervisor LAPIC page added to the loader's identity map.
#include "platform.h"

static word directory[512] __attribute__((aligned(4096)));
static word leaf[512] __attribute__((aligned(4096)));

static word identify(word logical, word round, word c, word d) {
    if (smp_cpu_id() != logical || c != 7 || d != 42) return ~0ULL;
    unsigned id, aux, function = 1;
    __asm__ volatile("cpuid" : "+a"(function), "=b"(id) :: "ecx", "edx");
    __asm__ volatile("rdtscp" : "=c"(aux) :: "rax", "rdx");
    if (aux != logical) return ~0ULL;
    return (id >> 24) | (round << 8);
}

void kernel_main(void) {
    word cr3;
    __asm__ volatile("mov %%cr3,%0" : "=r"(cr3));
    word *pml4 = (word *)cr3;
    word *pdpt = (word *)(pml4[0] & ~4095ULL);
    pdpt[3] = (word)directory | 3;
    directory[503] = (word)leaf | 3;
    leaf[0] = 0xfee0001b;
    flush_tlb();

    word count = smp_start(), ids[4];
    if (!count || count > 4 || smp_start() != count) return;
    for (word round = 0; round < 100; ++round) {
        for (word cpu = 1; cpu < count; ++cpu)
            smp_submit(cpu, identify, cpu, round, 7, 42);
        for (word cpu = 0; cpu < count; ++cpu) {
            word result = cpu ? smp_join(cpu) : identify(0, round, 7, 42);
            if (result >> 8 != round) return;
            if (round && ids[cpu] != (result & 255)) return;
            ids[cpu] = result & 255;
        }
    }
    for (const char *s = "APIC IDs"; *s; ++s) uart_write(*s);
    for (word cpu = 0; cpu < count; ++cpu) {
        uart_write(' ');
        uart_write('0' + ids[cpu]);
    }
    uart_write('\n');
    // The non-TCG fallback intentionally halts instead of using ACPI.
    // Signal successful completion through QEMU's test-only exit device.
    __asm__ volatile("outl %0,$0xf4" :: "a"(0x10));
}
