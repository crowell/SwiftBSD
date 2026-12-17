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
