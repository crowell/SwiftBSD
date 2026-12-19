// QEMU virt, non-secure EL1. The first four virt CPUs use Aff0 0..3
// under both TCG and HVF. PSCI owns absent and powered-off CPUs. Never
// let a secondary fall through _start or touch the boot stack and BSS.
//
// One mailbox per CPU. Only the boot CPU publishes jobs and joins them.
// The worker owns its mailbox until it publishes completion. The state
// word is 0 before startup, 1 when ready, 2 for a request and 3 for done.
// Each publication pairs STLR with LDAR. Complete stores before sending
// an event, since an event can arrive before the store becomes visible.
.section .text.smp,"ax",@progbits
.p2align 4
.global smp_cpu_id
smp_cpu_id:
    mrs x0, mpidr_el1
    and x0, x0, #255
    ret

// Giant has a next-ticket word and the ticket being served. Order
// allocation before the first check, paired with the release-side DSB.
// A waiter either sees the handoff or is counted by the notification.
.global smp_ticket_take
smp_ticket_take:
    ldr x1, =.Llocks
    add x1, x1, x0, lsl #7
1:  ldxr x0, [x1]
    add x2, x0, #1
    stxr w3, x2, [x1]
    cbnz w3, 1b
    add x1, x1, #8
    dmb ish
2:  ldar x2, [x1]
    cmp x2, x0
    b.eq 3f
    wfe
    b 2b
3:  ret

.global smp_ticket_drop
smp_ticket_drop:
    ldr x2, =.Llocks
    add x2, x2, x0, lsl #7
    add x2, x2, #8
    add x1, x1, #1
    stlr x1, [x2]
    // Do not wake every parked CPU on an uncontended syscall.
    dsb ish
    ldur x3, [x2, #-8]
    cmp x3, x1
    b.eq 1f
    sev
1:  ret

.global smp_ticket_tail
smp_ticket_tail:
    ldr x1, =.Llocks
    add x1, x1, x0, lsl #7
    ldar x0, [x1]
    ret

// Private notification word outside the mailbox payload. WFE consumes
// a previously delivered event if publication raced the idle transition.
.global smp_kick
smp_kick:
    ldr x1, =.Lslots+96
    add x1, x1, x0, lsl #7
    mov w2, #1
    stlr w2, [x1]
    dsb ishst
    sev
    ret

// Arm the boot CPU's timed wait while Giant still excludes publishers.
.global smp_prepare_idle
smp_prepare_idle:
    ldr x1, =.Lslots+96
    cmp x0, #0
    cset w0, ne
    lsl w0, w0, #1
    stlr w0, [x1]
    ret

.global smp_boot_notice
.set smp_boot_notice, .Lslots+96

.global smp_park
smp_park:
    ldr x1, =.Lslots+96
    add x1, x1, x0, lsl #7
    sevl
1:  wfe
    ldar w2, [x1]
    cbz w2, 1b
    stlr wzr, [x1]
    ret

.global smp_relax
smp_relax:
    yield
    ret

// The dispatcher publishes the new bounds between jobs. The next
// mailbox acquire makes both words visible before changing SP.
.global smp_install_stack
smp_install_stack:
    ldr x3, =.Lbounds
    add x3, x3, x0, lsl #4
    stp x1, x2, [x3]
    ret

.global smp_stack_remaining
smp_stack_remaining:
    cbz x0, 1f
    ldr x1, =.Lbounds
    add x1, x1, x0, lsl #4
    ldp x1, x2, [x1]
    cbnz x2, 2f
    ldr x1, =.Lstacks
    add x2, x1, x0, lsl #17
    sub x1, x2, #32, lsl #12
    b 2f
1:  ldr x1, =stack_bottom
    ldr x2, =stack_top
2:  mov x0, sp
    cmp x0, x2
    b.hi 3f
    subs x0, x0, x1
    csel x0, x0, xzr, hs
    ret
3:  mov x0, xzr
    ret

.global smp_start
smp_start:
    stp x29, x30, [sp, #-48]!
    mov x29, sp
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    ldr x20, =.Lslots
    ldr x19, [x20]             // slot 0 holds the published CPU count
    cbnz x19, .Lreturn
    mov x19, #1
    mrs x0, sctlr_el1
    tbz x0, #0, .Lpublish
    mrs x21, ttbr0_el1
    tst x21, #4095
    b.ne .Lpublish
    bl smp_cpu_id
    cbnz x0, .Lpublish
    ldr w0, =0x84000000         // PSCI_VERSION, same conduit as SYSTEM_OFF
    hvc #0
    tbnz w0, #31, .Lpublish
    cmp w0, #2                  // PSCI 0.2 or later
    b.lo .Lpublish
.Lnext_cpu:
    add x22, x20, x19, lsl #7
    ldr w0, =0xc4000003         // PSCI_CPU_ON (64-bit)
    mov x1, x19
    ldr x2, =.Lsecondary
    orr x3, x21, x19            // TTBR0 and CPU number, no data load before MMU
    dsb sy
    hvc #0
    cbnz w0, .Lpublish          // first missing CPU ends the contiguous pool
    mrs x1, cntfrq_el0
    mrs x2, cntvct_el0
.Lstarting:
    ldar x0, [x22]
    cbnz x0, .Lready
    yield
    isb
    mrs x3, cntvct_el0
    sub x3, x3, x2
    cmp x3, x1
    b.lo .Lstarting
    // A late CPU can only park in its own unused mailbox.
    b .Lpublish
.Lready:
    add x19, x19, #1
    cmp x19, #4
    b.lo .Lnext_cpu
.Lpublish:
    str x19, [x20]
.Lreturn:
    mov x0, x19
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #48
    ret

.p2align 6
.Lsecondary:
    msr daifset, #15
    msr spsel, #1
    and x19, x0, #4095
    bic x0, x0, #4095
    sub x1, x19, #1
    cmp x1, #3
    b.hs .Lpark
    mrs x1, mpidr_el1
    and x1, x1, #255
    cmp x1, x19
    b.ne .Lpark
    ldr x1, =.Lstacks
    add x1, x1, x19, lsl #17    // 128 KiB per worker, stack grows down
    mov sp, x1
    mov x29, xzr
    ldr x1, =vectors
    msr vbar_el1, x1
    mov x1, #(3 << 20)
    msr cpacr_el1, x1
    isb
    msr fpcr, xzr
    msr fpsr, xzr
    bl enable_mmu
    ldr x20, =.Lslots
    add x20, x20, x19, lsl #7
    mov x0, #1
    stlr x0, [x20]
.Lwork_loop:
    ldar x9, [x20]
    cmp x9, #2
    b.eq .Lexecute
    wfe
    b .Lwork_loop
.Lexecute:
    ldr x9, =.Lbounds
    add x9, x9, x19, lsl #4
    ldr x9, [x9, #8]
    cbz x9, 1f
    mov sp, x9
1:  ldr x9, [x20, #8]
    ldp x0, x1, [x20, #16]
    ldp x2, x3, [x20, #32]
    blr x9
    str x0, [x20, #48]
    mov x0, #3
    stlr x0, [x20]
    dsb ishst
    sev
    b .Lwork_loop
.Lpark:
    wfi
    b .Lpark

// x0 = worker index, x1 = kernel function, x2...x5 = arguments.
.global smp_submit
smp_submit:
    ldr x6, =.Lslots
    add x6, x6, x0, lsl #7
    str x1, [x6, #8]
    stp x2, x3, [x6, #16]
    stp x4, x5, [x6, #32]
    mov x7, #2
    stlr x7, [x6]
    dsb ishst
    sev
    ret

.global smp_join
smp_join:
    ldr x1, =.Lslots
    add x1, x1, x0, lsl #7
1:  ldar x2, [x1]
    cmp x2, #3
    b.eq 2f
    wfe
    b 1b
2:  ldr x0, [x1, #48]
    mov x2, #1
    str x2, [x1]
    ret
.ltorg

.section .bss.smp,"aw",@nobits
.p2align 7
.Llocks:
    .skip 2 * 128
.Lslots:
    .skip 4 * 128
.Lbounds:
    .skip 4 * 16
.p2align 12
.Lstacks:
    .skip 3 * 131072
