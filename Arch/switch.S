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

// The supervisor alias and the user view have the same lifetime. A
// worker switches once for the job and restores the idle root after its
// last Swift handler. Invalidate local global aliases as well as user VAs.
.global smp_vm_root
smp_vm_root:
    mrs x0, ttbr0_el1
    ret

.global smp_vm_switch
smp_vm_switch:
    clrex
    dsb ish
    msr ttbr0_el1, x0
    isb
    tlbi vmalle1
    dsb ish
    ic iallu
    dsb ish
    isb
    ret

.global smp_user_run
smp_user_run:
.global smp_user_retry
smp_user_retry:
    clrex
    b run_user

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
