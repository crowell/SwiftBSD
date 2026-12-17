// QEMU virt, architected generic counter and PL031 seconds since the epoch.
.text
.global clock_ticks, clock_frequency, clock_rtc
clock_ticks:
    isb
    mrs x0, cntvct_el0
    ret
clock_frequency:
    mrs x0, cntfrq_el0
    ret
clock_rtc:
    mov x0, #0x09010000
    ldr w0, [x0]
    ret

// QEMU virt GICv2, one CPU. WFI wakes on an asserted IRQ even though
// DAIF.I prevents taking the exception. Never unmask interrupts here.
// Only borrow the virtual timer and PPI 27 when both interfaces are idle.
.global clock_wait
clock_wait:
    mrs x1, daif
    tbz x1, #7, busy
    mrs x2, cntv_ctl_el0
    tbnz x2, #0, busy
    ldr x3, =quantum
    ldr x3, [x3]
    cbnz x3, idle_timer
    mrs x3, cntv_cval_el0
    mov x4, #0x08000000       // GICD
    add x5, x4, #0x10000      // GICC
    ldr w6, [x4]
    cbnz w6, busy
    ldr w6, [x5]
    cbnz w6, busy
    ldr w6, [x4, #0x100]      // GICD_ISENABLER0
    tbnz w6, #27, busy
    ldr w6, [x4, #0x200]      // GICD_ISPENDR0
    tbnz w6, #27, busy

    ldr w7, [x5, #4]          // GICC_PMR
    ldrb w8, [x4, #0x41b]     // GICD_IPRIORITYR for PPI 27
    strb wzr, [x4, #0x41b]
    mov w9, #0x80
    str w9, [x5, #4]
    mov w10, #(1 << 27)
    str w10, [x4, #0x100]
    mov w9, #1
    str w9, [x4]
    str w9, [x5]
    dsb sy
    msr cntv_cval_el0, x0
    msr cntv_ctl_el0, x9
1:  isb
    mrs x11, cntvct_el0
    cmp x11, x0
    b.hs 2f
    dsb sy
    wfi
    b 1b

    // The IRQ was never acknowledged, so no EOI is needed. Deassert its
    // level, clear any pending state and restore the idle configuration.
2:  msr cntv_ctl_el0, x2
    isb
    msr cntv_cval_el0, x3
    str wzr, [x5]
    str wzr, [x4]
    str w10, [x4, #0x180]     // GICD_ICENABLER0
    str w10, [x4, #0x280]     // GICD_ICPENDR0
    strb w8, [x4, #0x41b]
    str w7, [x5, #4]
    dsb sy
    isb
    mov x0, #1
    ret
busy:
    mov x0, #0
    ret

// QEMU virt with GICv2. Reserve virtual timer PPI 27 on this CPU after
// checking that firmware left the timer and both interfaces idle.
.global enable_preemption
enable_preemption:
    mrs x0, cntv_ctl_el0
    tbnz x0, #0, busy
    mrs x1, cntfrq_el0
    mov x2, #100
    udiv x1, x1, x2
    cbz x1, busy
    mov x4, #0x08000000
    add x5, x4, #0x10000
    ldr w6, [x4]
    cbnz w6, busy
    ldr w6, [x5]
    cbnz w6, busy
    ldr w6, [x4, #0x100]
    lsr w6, w6, #16
    cbnz w6, busy
    ldr w6, [x4, #0x200]
    tbnz w6, #27, busy
    strb wzr, [x4, #0x41b]
    mov w6, #0x80
    str w6, [x5, #4]
    mov w6, #(1 << 27)
    str w6, [x4, #0x100]
    mov w0, #1
    str w0, [x4]
    str w0, [x5]
    dsb sy
    ldr x2, =quantum
    str x1, [x2]
    ret

// IRQs are masked in EL1. Only take an interrupt across ERET into EL0.
.global quantum_start, quantum_end
quantum_start:
    ldr x1, =quantum
    ldr x1, [x1]
    cbz x1, 1f
    msr cntv_tval_el0, x1
    mov x2, #1
    msr cntv_ctl_el0, x2
    isb
1:  ret

quantum_end:
    ldr x1, =quantum
    ldr x1, [x1]
    cbz x1, 2f
    mov x4, #0x08000000
    add x5, x4, #0x10000
    cbz x0, 1f
    ldr w6, [x5, #12]         // GICC_IAR
1:  msr cntv_ctl_el0, xzr
    isb
    mov w7, #(1 << 27)
    str w7, [x4, #0x280]      // clear even on a simultaneous SVC
    dsb sy
    cbz x0, 2f
    and w7, w6, #1023
    cmp w7, #1020
    b.hs 2f
    str w6, [x5, #16]         // GICC_EOIR
    dsb sy
2:  ret

idle_timer:
    msr cntv_cval_el0, x0
    mov x1, #1
    msr cntv_ctl_el0, x1
1:  isb
    mrs x1, cntvct_el0
    cmp x1, x0
    b.hs 2f
    dsb sy
    wfi
    b 1b
2:  mov x8, x30
    mov x0, xzr
    bl quantum_end
    mov x0, #1
    ret x8

.bss
.balign 8
quantum: .zero 8
