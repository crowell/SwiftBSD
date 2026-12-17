// Prime the writable translation. Fork must revoke it on both sides.
.text
.Lstart:
    movl $(RW_PAGE + 64), %edi
    movq $0x1357, (%rdi)
    movl $2, %eax                // fork
    syscall
    jc .Lbad
    movq %rax, %r15
    cmpq $0x1357, (%rdi)
    jne .Lbad
    movl $0xfeed, %r12d
    testq %r15, %r15
    jnz .Lstore
    movl $0xc11d, %r12d

.Lstore:
    movl $0x123, %ecx
    movl $0x456, %r11d
    movq %r12, %xmm0
    movq %r12, %xmm15
    pslldq $8, %xmm15
    std
    stc
    movq %r12, (%rdi)            // retry at ring 3 with RCX/R11 live
    jnc .Lbad
    pushfq                       // can itself fault on the shared stack
    popq %rax
    cld
    testl $0x400, %eax
    jz .Lbad
    cmpq $0x123, %rcx
    jne .Lbad
    cmpq $0x456, %r11
    jne .Lbad
    movq %xmm0, %rax
    cmpq %r12, %rax
    jne .Lbad
    psrldq $8, %xmm15
    movq %xmm15, %rax
    cmpq %r12, %rax
    jne .Lbad
    cmpq %r12, (%rdi)
    jne .Lbad
    testq %r15, %r15
    jz .Lchild

    movq %r15, %rdi
    leaq -16(%rsp), %rsi
    xorl %edx, %edx
    xorl %r10d, %r10d
    movl $7, %eax                // wait4
    syscall
    jc .Lbad
    cmpq %r15, %rax
    jne .Lbad
    cmpl $(37 << 8), -16(%rsp)
    jne .Lbad
    cmpq $0xfeed, (RW_PAGE + 64)
    jne .Lbad
    movl $1, %edi
    leaq .Lmessage(%rip), %rsi
    movl $7, %edx
    movl $4, %eax                // write
    syscall
    jc .Lbad
    xorl %edi, %edi
    jmp .Lexit
.Lchild:
    movl $37, %edi
.Lexit:
    movl $1, %eax
    syscall
.Lbad:
    ud2
.Lmessage:
    .ascii "COW_OK\n"
    .long .Lbad - .Lstart
