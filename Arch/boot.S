// Entry contract: QEMU virt, AArch64, boot CPU, non-secure EL1, MMU off.
.section .text.boot,"ax",@progbits
.global _start
_start:
    msr daifset, #15
    msr spsel, #1
    ldr x0, =stack_top
    mov sp, x0
    ldr x0, =vectors
    msr vbar_el1, x0
    mov x0, #(3 << 20)
    msr cpacr_el1, x0
    isb
    ldr x0, =bss_start
    ldr x1, =bss_end
1:  cmp x0, x1
    b.hs 2f
    stp xzr, xzr, [x0], #16
    b 1b
2:  bl cpu_random
    cbz x0, 3f
    ldr x1, =__stack_chk_guard
    str x0, [x1]
3:  bl kernel_main
    b power_off

.text
.global kernel_identity
kernel_identity:
    ldr x0, =osreldate
    ret

.global kernel_image_size
kernel_image_size:
    ldr x0, =stack_top
    ldr x1, =_start
    sub x0, x0, x1
    ret

.global guest_address, guest_size, writable_start
guest_address:
    ldr x0, =guest_begin
    ret
guest_size:
    ldr x0, =guest_end
    ldr x1, =guest_begin
    sub x0, x0, x1
    ret
writable_start:
    ldr x0, =data_start
    ret

.global uart_write
uart_write:
    mov x1, #0x09000000
1:  ldr w2, [x1, #24]
    tbnz w2, #5, 1b
    str w0, [x1]
    ret

.global power_off
power_off:
    ldr x0, =0x84000008    // PSCI SYSTEM_OFF
    hvc #0
1:  wfi
    b 1b

.global arm64_has_bti
arm64_has_bti:
    mrs x0, id_aa64pfr1_el1
    and x0, x0, #15         // ID_AA64PFR1_EL1.BT
    cmp x0, #1
    cset x0, eq
    ret

// ID_AA64ISAR0_EL1.CRC32 advertises the optional Armv8.0 extension.
// All data words come from bounds-checked Swift spans, never a raw pointer.
.global arm64_has_crc32
arm64_has_crc32:
    mrs x0, id_aa64isar0_el1
    ubfx x0, x0, #16, #4
    cmp x0, #1
    cset x0, eq
    ret

.arch_extension crc
.global arm64_crc32_words
arm64_crc32_words:
    crc32x w0, w0, x1
    crc32x w0, w0, x2
    crc32x w0, w0, x3
    crc32x w0, w0, x4
    ret

// UFS uses the Castagnoli polynomial, unlike v7 data volumes.
.global arm64_crc32c_words
arm64_crc32c_words:
    crc32cx w0, w0, x1
    crc32cx w0, w0, x2
    crc32cx w0, w0, x3
    crc32cx w0, w0, x4
    ret
.arch_extension nocrc

.global enable_mmu
enable_mmu:
    // 39-bit TTBR0, 4 KiB granule, inner shareable WBWA, no TTBR1.
    // MAIR 0 = normal WBWA, 1 = device nGnRnE. QEMU virt places PCI
    // BARs above 64 GiB. Use the advertised PA range, capped at 48 bits
    // for our standard 4 KiB translation descriptors.
    dsb sy
    msr ttbr0_el1, x0
    mov x0, #0xff
    msr mair_el1, x0
    mrs x1, id_aa64mmfr0_el1
    and x1, x1, #15
    mov x2, #5
    cmp x1, x2
    csel x1, x1, x2, lo
    ldr x0, =0x00803519
    orr x0, x0, x1, lsl #32
    msr tcr_el1, x0
    isb
    tlbi vmalle1
    dsb sy
    isb
    mrs x0, sctlr_el1
    orr x0, x0, #1
    orr x0, x0, #4
    orr x0, x0, #0x1000
    // FreeBSD arm64 userland reads CTR_EL0 and performs cache maintenance
    // by VA. The CPU checks EL0 translation and permissions on each VA.
    orr x0, x0, #(1 << 15) // UCT
    orr x0, x0, #(1 << 26) // UCI
    orr x0, x0, #0x80000  // WXN
    msr sctlr_el1, x0
    isb
    ret

.global flush_tlb, clean_code, sync_code
.global flush_page
flush_page:
    lsr x0, x0, #12
    lsr x1, x1, #12
    dsb ishst
    tlbi vaale1, x0
    tlbi vaale1, x1
    dsb ish
    isb
    ret
flush_tlb:
    dsb ishst
    tlbi vmalle1
    dsb ish
    isb
    ret

// Clean just the newly written executable lines to the point of unification.
// The caller supplies a mapped supervisor range. One subsequent sync_code
// completes all cleans before invalidating the instruction cache, including
// user aliases. CTR_EL0.IDC allows that first barrier to suffice by itself.
clean_code:
    cbz x1, 2f
    mrs x2, ctr_el0
    tbnz x2, #28, 2f
    ubfx x2, x2, #16, #4     // DminLine in log2(words)
    mov x3, #4
    lsl x3, x3, x2
    add x1, x0, x1           // exclusive end, within the 32-bit RAM map
    sub x2, x3, #1
    bic x0, x0, x2
1:  dc cvau, x0
    add x0, x0, x3
    cmp x0, x1
    b.lo 1b
2:  ret
.global memory_fence
memory_fence:
    dmb ish
    ret
sync_code:
    dsb ish
    ic iallu
    dsb ish
    isb
    ret

// Freestanding intrinsics emitted by the optimizer. Only ordinary RAM.
.global memcpy, memmove, memset, bzero
memmove:
    cmp x0, x1
    b.ls memcpy
    sub x3, x0, x1
    cmp x3, x2
    b.hs memcpy
    // Overlap with destination above source. Load a complete block
    // before either store, walking backwards from the exclusive end.
    add x3, x0, x2
    add x1, x1, x2
    cmp x2, #16
    b.lo 4f
    // The end pointers need not be aligned. Before enabling the MMU
    // use byte accesses, which are valid for the bootstrap memory type.
    mrs x4, sctlr_el1
    tbz x4, #0, 4f
    cmp x2, #64
    b.lo 2f
1:  ldp q2, q3, [x1, #-32]
    ldp q0, q1, [x1, #-64]!
    stp q2, q3, [x3, #-32]
    stp q0, q1, [x3, #-64]!
    sub x2, x2, #64
    cmp x2, #64
    b.hs 1b
2:  tbz x2, #5, 3f
    ldp q0, q1, [x1, #-32]!
    stp q0, q1, [x3, #-32]!
3:  tbz x2, #4, 7f
    ldr q0, [x1, #-16]!
    str q0, [x3, #-16]!
7:  and x2, x2, #15
4:  cbz x2, 6f
5:  ldrb w4, [x1, #-1]!
    strb w4, [x3, #-1]!
    subs x2, x2, #1
    b.ne 5b
6:  ret

// Forward copies also implement memmove when destination is below
// source. Keep x0 as the return value and touch only the given range.
// For long copies and fills align the destination before paired stores.
memcpy:
    mov x3, x0
    cmp x2, #16
    b.lo 8f
    cmp x2, #64
    b.lo 2f
    tst x3, #15
    b.eq 1f
    cmp x2, #1024
    b.lo 1f
7:  ldrb w4, [x1], #1
    strb w4, [x3], #1
    sub x2, x2, #1
    tst x3, #15
    b.ne 7b
1:  ldp q2, q3, [x1, #32]
    ldp q0, q1, [x1], #64
    stp q2, q3, [x3, #32]
    stp q0, q1, [x3], #64
    sub x2, x2, #64
    cmp x2, #64
    b.hs 1b
2:  tbz x2, #5, 3f
    ldp q0, q1, [x1], #32
    stp q0, q1, [x3], #32
3:  tbz x2, #4, 4f
    ldr q0, [x1], #16
    str q0, [x3], #16
4:  and x2, x2, #15
8:  cbz x2, 6f
5:  ldrb w4, [x1], #1
    strb w4, [x3], #1
    subs x2, x2, #1
    b.ne 5b
6:  ret

bzero:
    mov x2, x1
    mov w1, wzr
memset:
    mov x3, x0
    cmp x2, #16
    b.lo 8f
    dup v0.16b, w1
    cmp x2, #64
    b.lo 2f
    tst x3, #15
    b.eq 1f
    cmp x2, #1024
    b.lo 1f
7:  strb w1, [x3], #1
    sub x2, x2, #1
    tst x3, #15
    b.ne 7b
1:  stp q0, q0, [x3, #32]
    stp q0, q0, [x3], #64
    sub x2, x2, #64
    cmp x2, #64
    b.hs 1b
2:  tbz x2, #5, 3f
    stp q0, q0, [x3], #32
3:  tbz x2, #4, 4f
    str q0, [x3], #16
4:  and x2, x2, #15
8:  cbz x2, 6f
5:  strb w1, [x3], #1
    subs x2, x2, #1
    b.ne 5b
6:  ret

// Diagnostic stack protector sentinel, not a source of entropy.
.global __stack_chk_fail
__stack_chk_fail:
    brk #1
    b power_off
.section .rodata
#include "identity.inc"
.balign 8
.global __stack_chk_guard
__stack_chk_guard:
    .quad 0x43a6d281f70a0d00

.text
.global cpu_random
cpu_random:
    mrs x0, id_aa64isar0_el1
    lsr x0, x0, #60
    cbz x0, 2f
    mov x1, #16
1:  mrs x0, S3_3_C2_C4_0 // RNDR
    b.ne 2f
    subs x1, x1, #1
    b.ne 1b
    mov x0, xzr
2:  ret

.global uart_read
uart_read:
    mov x1, #0x09000000
1:  ldr w2, [x1, #24]
    tbnz w2, #4, 1b
    ldrb w0, [x1]
    ret

.text
.global world_address, world_size
world_address:
    ldr x0, =world_begin
    ret
world_size:
    ldr x0, =world_end
    ldr x1, =world_begin
    sub x0, x0, x1
    ret

.global uart_ready
uart_ready:
    mov x1, #0x09000000
    ldr w0, [x1, #24]
    ubfx w0, w0, #4, #1
    eor w0, w0, #1
    ret

#include "arm64/smp.S"
