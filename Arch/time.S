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

// QEMU virt GICv2. Do not enable the distributor while another
// source can fire. SGIs may be permanently enabled, so check their pending
// bits. The GICD_TYPER field limits this scan to 31 additional banks.
.macro require_idle_gic worker=0
    ldr w6, [x4]
.if \worker
    // The boot CPU already owns the shared distributor when an AP
    // initializes its banked interface and private peripheral interrupts.
    cmp x10, #0
    cset w7, ne
    cmp w6, w7
    b.ne busy
.else
    cbnz w6, busy
.endif
    ldr w6, [x5]
    cbnz w6, busy
    ldr w6, [x5, #0x14]       // GICC_RPR
    cmp w6, #255
    b.ne busy
    ldr w6, [x4, #0x100]      // GICD_ISENABLER0
    tst w6, #0xffff0000
    b.ne busy
    ldr w6, [x4, #0x200]      // GICD_ISPENDR0
    tbnz w6, #27, busy
    tst w6, #0xffff
    b.ne busy
    ldr w6, [x4, #0x300]      // GICD_ISACTIVER0
    tbnz w6, #27, busy
    ldr w6, [x4, #4]          // GICD_TYPER.ITLinesNumber
    and w6, w6, #31
    add x7, x4, #0x100
1:  cbz w6, 2f
    ldr w8, [x7, x6, lsl #2]
    cbnz w8, busy
    sub w6, w6, #1
    b 1b
2:
.endm

// WFI wakes on an asserted IRQ even though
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
#ifdef GICV3
    b busy
#else
    mrs x3, cntv_cval_el0
    mov x4, #0x08000000       // GICD
    add x5, x4, #0x10000      // GICC
    require_idle_gic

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
#endif
busy:
    mov x0, #0
    ret

// The boot CPU initializes the distributor exactly once. After that,
// secondary CPUs reserve their own virtual timer and banked GIC state.
.global enable_preemption, smp_user_init
smp_user_init:
    mrs x10, mpidr_el1
    and x10, x10, #255
    cmp x10, x0
    b.ne busy
    sub x2, x10, #1
    cmp x2, #3
    b.hs busy
    ldr x2, =quantum
    ldr x2, [x2]
    cbz x2, busy
    b .Ltimer_setup
enable_preemption:
    mov x10, #0
.Ltimer_setup:
    // Trap EL0 timer programming and DAIF changes even on fallback.
    // Preserve the platform's counter-read permissions.
    mrs x2, cntkctl_el1
    bic x2, x2, #0x300          // EL0VTEN and EL0PTEN
    msr cntkctl_el1, x2
    mrs x2, sctlr_el1
    bic x2, x2, #0x200          // UMA
    msr sctlr_el1, x2
    isb
    mrs x2, daif
    tbz x2, #7, busy
    mrs x0, cntv_ctl_el0
    tbnz x0, #0, busy
    mrs x1, cntfrq_el0
    mov x2, #100
    udiv x1, x1, x2
    cbz x1, busy
    mov x4, #0x08000000
#ifdef GICV3
    // QEMU virt has a pair of 64 KiB redistributor frames per CPU.
    // Check the affinity before changing any private interrupt state.
    mov x5, #0x080a0000
    add x5, x5, x10, lsl #17
    ldr x6, [x5, #8]           // HVF requires a full 64-bit GICR_TYPER read
    lsr x6, x6, #32
    cmp w6, w10
    b.ne busy
    ldr w6, [x5, #0x14]
    bic w6, w6, #2
    str w6, [x5, #0x14]
    mov x7, #65536
1:  ldr w6, [x5, #0x14]
    tbz w6, #2, 2f
    subs x7, x7, #1
    b.ne 1b
    b busy
2:  add x5, x5, #0x10000
    mov w6, #(1 << 27)
    str w6, [x5, #0x80]
    mov w7, #0x40
    strb w7, [x5, #0x41b]
    str w6, [x5, #0x100]
    cbnz x10, 3f
    mov w6, #0x12
    str w6, [x4]
3:  dsb sy
    mov x0, #1
    msr ICC_SRE_EL1, x0
    isb
    msr ICC_CTLR_EL1, xzr
    mov x7, #0x80
    msr ICC_PMR_EL1, x7
    msr ICC_IGRPEN1_EL1, x0
    isb
#else
    add x5, x4, #0x10000
    require_idle_gic 1
    strb wzr, [x4, #0x41b]
    mov w6, #0x80
    str w6, [x5, #4]
    mov w6, #(1 << 27)
    str w6, [x4, #0x100]
    mov w0, #1
    cbnz x10, 3f
    str w0, [x4]
3:  str w0, [x5]
    dsb sy
#endif
    ldr x2, =quantum
    str x1, [x2, x10, lsl #3]
    cbnz x10, .Ltimer_probe
    ret

// A failed AP timer would strand a thread in EL0 indefinitely. With
// IRQs masked, require an actual pending timer on this CPU before it
// can accept user threads. A worker that fails remains kernel-only.
.Ltimer_probe:
    mov x0, #1
    msr cntv_tval_el0, x0
    msr cntv_ctl_el0, x0
    isb
    mov x7, #65536
1:
#ifdef GICV3
    mrs x6, ICC_HPPIR1_EL1
#else
    ldr w6, [x5, #24]
    and w6, w6, #1023
#endif
    cmp w6, #27
    b.eq 2f
    subs x7, x7, #1
    b.ne 1b
    msr cntv_ctl_el0, xzr
    isb
    b .Lprobe_failed
2:  mov x9, x30
    mov x0, #-1
    bl quantum_end
    mov x30, x9
    cmp x0, #-1
    b.ne .Lprobe_failed
    mov x0, #1
    ret
.Lprobe_failed:
    ldr x1, =quantum
    str xzr, [x1, x10, lsl #3]
    b busy

// Each CPU needs its own timer state. One CPU falling back to
// cooperative scheduling must not strand an AP in EL0.
.macro load_quantum
    ldr x1, =quantum
    mrs x2, mpidr_el1
    and x2, x2, #3
    ldr x1, [x1, x2, lsl #3]
.endm

// IRQs are masked in EL1. Only take an interrupt across ERET into EL0.
.global quantum_start, quantum_end
quantum_start:
    mov x3, #0xc0              // mask FIQ and IRQ unless we own the timer
    load_quantum
    cbz x1, 1f
    msr cntv_tval_el0, x1
    mov x2, #1
    msr cntv_ctl_el0, x2
    isb
    mov x3, #0x40              // no FIQ handler
1:  ret

// X0 is zero for a synchronous exception or -1 for an IRQ. Return 1 to
// retry the saved context when no timer interrupt was actually claimed.
quantum_end:
    load_quantum
    cbz x1, no_timer
#ifdef GICV3
    cbz x0, 1f
    mrs x6, ICC_IAR1_EL1
1:  msr cntv_ctl_el0, xzr
    isb
    cbz x0, 2f
    cmp x6, #1020
    b.hs no_timer
    msr ICC_EOIR1_EL1, x6
    isb
    cmp x6, #27
    b.ne no_timer
2:  ret
#else
    mov x4, #0x08000000
    add x5, x4, #0x10000
    cbz x0, 1f
    ldr w6, [x5, #24]         // GICC_HPPIR does not acknowledge the IRQ
    and w6, w6, #1023
    cmp w6, #27
    b.ne 1f
    ldr w6, [x5, #12]         // GICC_IAR, retain the complete EOI token
1:  msr cntv_ctl_el0, xzr
    isb
    mov w7, #(1 << 27)
    str w7, [x4, #0x280]      // clear even on a simultaneous SVC
    dsb sy
    cbz x0, 2f
    and w7, w6, #1023
    cmp w7, #27
    b.ne other_irq
    str w6, [x5, #16]         // GICC_EOIR
    dsb sy
2:  ret

other_irq:
    cmp w7, #1020
    b.hs no_timer             // spurious, no EOI
    // Unexpected source. Leave the distributor and other CPUs' timers
    // intact. APs yield to the boot CPU without claiming a foreign IRQ.
    cbnz x2, 2b
    str wzr, [x5]
    mov w7, #(1 << 27)
    str w7, [x4, #0x180]
    dsb sy
    ldr x1, =quantum
    str xzr, [x1]
#endif
no_timer:
    cmp x0, #0
    cset x0, ne
    ret

idle_timer:
    msr cntv_cval_el0, x0
    mov x1, #1
    msr cntv_ctl_el0, x1
1:  isb
    mrs x1, cntvct_el0
    cmp x1, x0
    b.hs 2f
    // An AP can make a CPU 0 continuation runnable before the next
    // clock tick. SEV also covers a publication between LDAR and WFE.
    ldr x3, =smp_boot_notice
    ldar w4, [x3]
    tbnz w4, #0, 2f
    dsb sy
    tbz w4, #1, 3f
    wfe
    b 1b
3:  wfi                      // no work on other CPUs
    b 1b
2:  mov x8, x30
    mov x0, xzr
    bl quantum_end
    mov x0, #1
    ret x8

.bss
.balign 8
quantum: .zero 4 * 8
