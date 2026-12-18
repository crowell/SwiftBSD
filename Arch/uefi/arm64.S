.text
.global enter_arm64
.p2align 6
enter_arm64:
    msr daifset, #15
    // Clean the copied FDT, flat kernel and SBF1 volume to the point of
    // coherency before dropping the firmware's cacheable identity map.
    mrs x2, ctr_el0
    ubfx x2, x2, #16, #4
    mov x3, #4
    lsl x3, x3, x2
    mov x4, #0x40000000
1:  dc cvac, x4
    add x4, x4, x3
    cmp x4, x0
    b.lo 1b
    mov x4, #0x80000000
2:  dc cvac, x4
    add x4, x4, x3
    cmp x4, x1
    b.lo 2b
    dsb sy
    ic iallu
    dsb sy
    isb
    mrs x0, sctlr_el1
    bic x0, x0, #1
    bic x0, x0, #4
    bic x0, x0, #0x1000
    msr sctlr_el1, x0
    isb
    tlbi vmalle1
    dsb sy
    isb
    // Some firmware leaves an unmapped stack guard in the reclaimed
    // region. Use physical addresses after disabling translation. Clean
    // and invalidate retired tables and scratch before the kernel reuses
    // their pages with caching off.
    mov x4, #0x44000000
    mov x5, #0x48100000
3:  dc civac, x4
    add x4, x4, x3
    cmp x4, x5
    b.lo 3b
    dsb sy
    movz x0, #0x4020, lsl #16
    br x0

.section .rdata,"dr"
.balign 8
.global kernel
kernel:
    .quad payload, payload_end - payload
.balign 16
payload:
    .incbin PAYLOAD
payload_end:
