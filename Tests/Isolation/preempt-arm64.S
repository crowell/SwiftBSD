// The parent sleeps so only a hardware IRQ can break the syscall-free loop.
.text
.Lstart:
    mov x8, #2
    svc #0
    b.cs .Lbad
    cbnz x0, .Lparent
    mov x0, #1
    adr x1, .Lmessage
    mov x2, #13
    mov x8, #4
    svc #0
    b.cs .Lbad
.Lspin:
    b .Lspin
.Lparent:
    mov x19, x0
    adr x0, .Ldelay
    mov x1, #0
    mov x8, #240
    svc #0
    b.cs .Lbad
    mov x0, x19
    mov x1, #9
    mov x8, #37
    svc #0
    b.cs .Lbad
    mov x0, x19
    ldr x1, =RW_PAGE
    mov x2, #0
    mov x3, #0
    mov x8, #7
    svc #0
    b.cs .Lbad
    cmp x0, x19
    b.ne .Lbad
    ldr x1, =RW_PAGE
    ldr w2, [x1]
    cmp w2, #9
    b.ne .Lbad
    mov x0, #0
    mov x8, #1
    svc #0
.Lbad:
    brk #0
.Lmessage:
    .ascii "SPIN_STARTED\n"
    .balign 8
.Ldelay:
    .quad 0, 100000000
    .ltorg
    .long .Lspin - .Lstart
