// UserFrame layout in platform.h. Only EL0 SVC, faults and IRQs return.
// Save all user GPR and FP state, never expose kernel registers to EL0.
.text
.balign 2048
.global vectors
vectors:
.rept 8
    b fatal_vector
    .balign 128
.endr
    b return_to_kernel
    .balign 128
    b return_from_irq
    .balign 128
.rept 6
    b fatal_vector
    .balign 128
.endr
fatal_vector:
    mrs x0, esr_el1
    mrs x1, elr_el1
    mrs x2, far_el1
    bl kernel_fault
    b power_off

.macro gp op
    \op x0, x1, [x30, #0]
    \op x2, x3, [x30, #16]
    \op x4, x5, [x30, #32]
    \op x6, x7, [x30, #48]
    \op x8, x9, [x30, #64]
    \op x10, x11, [x30, #80]
    \op x12, x13, [x30, #96]
    \op x14, x15, [x30, #112]
    \op x16, x17, [x30, #128]
    \op x18, x19, [x30, #144]
    \op x20, x21, [x30, #160]
    \op x22, x23, [x30, #176]
    \op x24, x25, [x30, #192]
    \op x26, x27, [x30, #208]
    \op x28, x29, [x30, #224]
.endm
.macro simd op
    \op q0, q1, [x30, #304]
    \op q2, q3, [x30, #336]
    \op q4, q5, [x30, #368]
    \op q6, q7, [x30, #400]
    \op q8, q9, [x30, #432]
    \op q10, q11, [x30, #464]
    \op q12, q13, [x30, #496]
    \op q14, q15, [x30, #528]
    \op q16, q17, [x30, #560]
    \op q18, q19, [x30, #592]
    \op q20, q21, [x30, #624]
    \op q22, q23, [x30, #656]
    \op q24, q25, [x30, #688]
    \op q26, q27, [x30, #720]
    \op q28, q29, [x30, #752]
    \op q30, q31, [x30, #784]
.endm

// APs execute the same EL0 return path as the BSP on a private kernel
// stack. The BSP may have replaced this address space or its executable
// pages since our last job. Refresh both local caches before entering it.
.global smp_user_run
smp_user_run:
    clrex
    cbz x2, .Lrefresh_user
    // x2 includes this AP's ASID. Both roots have identical privileged
    // mappings, including the private stack and the shared frame.
    mrs x3, ttbr0_el1
    stp x3, x30, [sp, #-16]!
    dsb ish
    msr ttbr0_el1, x2
    isb
    bl .Lrefresh_user
    // Preserve x0 (ESR or timer result). Complete user accesses before
    // the BSP can reclaim the isolated tables or reuse the worker ASID.
    ldp x2, x30, [sp], #16
    dsb ish
    msr ttbr0_el1, x2
    isb
    tlbi vmalle1
    dsb ish
    isb
    ret

.Lrefresh_user:
    dsb ish
    tlbi vmalle1
    dsb ish
    ic iallu
    dsb ish
    isb
    b run_user

// No BSP page-table or executable-code mutation can occur between pure
// syscalls in one SMP job. Reuse this CPU's translations on later entries.
// The original root is restored before Swift touches its private job again.
.global smp_user_retry
smp_user_retry:
    clrex
    cbz x2, run_user
    mrs x3, ttbr0_el1
    stp x3, x30, [sp, #-16]!
    dsb ish
    msr ttbr0_el1, x2
    isb
    bl run_user
    ldp x2, x30, [sp], #16
    dsb ish
    msr ttbr0_el1, x2
    isb
    ret

.global run_user
run_user:
    sub sp, sp, #192
    stp x0, x30, [sp]
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    stp x29, x18, [sp, #96]
    stp d8, d9, [sp, #112]
    stp d10, d11, [sp, #128]
    stp d12, d13, [sp, #144]
    stp d14, d15, [sp, #160]
resume_user:
    bl quantum_start
    ldr x30, [sp]
    ldp x0, x1, [x30, #248]
    msr sp_el0, x0
    msr elr_el1, x1
    ldp x0, x1, [x30, #264]
    // An IRQ can interrupt an indirect branch before its target runs.
    // Retain BTYPE, NZCV and debugger single-step. EL0t and DAIF stay
    // kernel-controlled. MDSCR.SS is per-CPU, so derive it from this frame
    // each time a potentially different user task enters on the CPU.
    and x2, x0, #0xc00
    and x4, x0, #0x200000
    orr x2, x2, x4
    mrs x4, mdscr_el1
    and x5, x4, #1
    eor x5, x5, x2, lsr #21
    cbz x5, 1f
    bic x4, x4, #1
    orr x4, x4, x2, lsr #21
    msr mdscr_el1, x4
    isb
1:
    and x0, x0, #0xf0000000
    orr x0, x0, x2
    orr x0, x0, x3            // FIQ and IRQ masks from quantum_start
    msr spsr_el1, x0
    msr tpidr_el0, x1
    ldp x0, x1, [x30, #280]
    msr fpcr, x0
    msr fpsr, x1
    simd ldp
    gp ldp
    ldr x30, [x30, #240]
    eret

return_from_irq:
    str x30, [sp, #176]
    mov x30, #-1
    str x30, [sp, #184]
    b save_frame
return_to_kernel:
    str x30, [sp, #176]
    str xzr, [sp, #184]
save_frame:
    ldr x30, [sp]
    gp stp
    simd stp
    ldr x0, [sp, #176]
    mrs x1, sp_el0
    stp x0, x1, [x30, #240]
    mrs x0, elr_el1
    mrs x1, spsr_el1
    stp x0, x1, [x30, #256]
    mrs x0, tpidr_el0
    mrs x1, fpcr
    stp x0, x1, [x30, #272]
    mrs x0, fpsr
    mrs x1, far_el1
    stp x0, x1, [x30, #288]
    msr fpcr, xzr
    msr fpsr, xzr
    ldr x0, [sp, #184]
    bl quantum_end
    cmp x0, #1
    b.eq resume_user          // spurious or unsupported IRQ, no syscall
    ldr x30, [sp, #8]
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x18, [sp, #96]
    ldp d8, d9, [sp, #112]
    ldp d10, d11, [sp, #128]
    ldp d12, d13, [sp, #144]
    ldp d14, d15, [sp, #160]
    ldr x0, [sp, #184]
    add sp, sp, #192
    cbnz x0, 1f
    mrs x0, esr_el1
1:
    ret
