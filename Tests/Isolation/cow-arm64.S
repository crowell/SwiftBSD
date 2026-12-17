// Prime the writable translation. Fork must revoke it on both sides.
.text
.Lstart:
    ldr x19, =(RW_PAGE + 64)
    mov x20, #0x1357
    str x20, [x19]
    mov x8, #2                   // fork
    svc #0
    b.cs .Lbad
    mov x21, x0
    ldr x9, [x19]
    cmp x9, x20
    b.ne .Lbad
    mov x20, #0xfeed
    cbnz x21, .Lstore
    mov x20, #0xc11d

.Lstore:
    mov x1, #0x123
    mov x30, #0x456
    fmov d0, x20
    dup v31.2d, x20
    cmp x20, x20                 // NZCV = 0110
    str x20, [x19]               // retry the faulting store at EL0
    b.ne .Lbad
    b.cc .Lbad
    b.mi .Lbad
    b.vs .Lbad
    cmp x1, #0x123
    b.ne .Lbad
    cmp x30, #0x456
    b.ne .Lbad
    fmov x9, d0
    cmp x9, x20
    b.ne .Lbad
    umov x9, v31.d[1]
    cmp x9, x20
    b.ne .Lbad
    ldr x9, [x19]
    cmp x9, x20
    b.ne .Lbad
    cbz x21, .Lchild

    mov x0, x21
    sub x1, sp, #16
    mov x2, #0
    mov x3, #0
    mov x8, #7                   // wait4
    svc #0
    b.cs .Lbad
    cmp x0, x21
    b.ne .Lbad
    ldur w9, [sp, #-16]
    mov w10, #(37 << 8)
    cmp w9, w10
    b.ne .Lbad
    ldr x9, [x19]
    mov x10, #0xfeed
    cmp x9, x10
    b.ne .Lbad
    mov x0, #1
    adr x1, .Lmessage
    mov x2, #7
    mov x8, #4                   // write
    svc #0
    b.cs .Lbad
    mov x0, #0
    b .Lexit
.Lchild:
    mov x0, #37
.Lexit:
    mov x8, #1
    svc #0
.Lbad:
    brk #0
.Lmessage:
    .ascii "COW_OK\n"
    .ltorg
    .long .Lbad - .Lstart
