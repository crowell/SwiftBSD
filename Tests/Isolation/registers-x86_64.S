// The parent makes no system calls while it waits for a signal. The child
// cannot run until a timer interrupt has preserved the parent's registers.
.text
.Lstart:
    subq $40, %rsp
    leaq .Lhandler(%rip), %rax
    movq %rax, (%rsp)
    movq $0x40, 8(%rsp)          // struct sigaction, SA_SIGINFO
    movq $0, 16(%rsp)
    movq $0, 24(%rsp)
    movq $0, 32(%rsp)            // handler completion flag
    movl $30, %edi               // SIGUSR1
    movq %rsp, %rsi
    xorl %edx, %edx
    movl $416, %eax              // sigaction
    syscall
    jc .Lbad
    movl $20, %eax               // getpid
    syscall
    movl %eax, %r15d
    movl $2, %eax                // fork
    syscall
    jc .Lbad
    testl %eax, %eax
    jz .Lchild

    movl $0xa12345, %r12d
    movq %r12, %xmm0
    movq %r12, %xmm15
    movq %r12, -128(%rsp)        // interrupted function's red zone
    movl $0x123, %ecx
    movl $0x456, %r11d
    std
.Lspin:
    cmpq $1, 32(%rsp)
    jne .Lspin
    pushfq
    popq %rax
    cld
    testl $0x400, %eax
    jz .Lbad
    cmpq $0x123, %rcx
    jne .Lbad
    cmpq $0x456, %r11
    jne .Lbad
    cmpq $0xa12345, %r12
    jne .Lbad
    cmpq %r12, -128(%rsp)
    jne .Lbad
    movq %xmm0, %rax
    cmpq %rax, %r12
    jne .Lbad
    movq %xmm15, %rax
    cmpq %rax, %r12
    jne .Lbad
    leaq .Lmessage(%rip), %rsi
    movl $1, %edi
    movl $4, %eax                // write
    movl $13, %edx
    syscall
    jc .Lbad
    jmp .Lexit

.Lchild:
    movq $0, (%rsp)
    movq $59000000, 8(%rsp)      // let the parent run for several quanta
    movq %rsp, %rdi
    xorl %esi, %esi
    movl $240, %eax              // nanosleep
    syscall
    jc .Lbad
    movl %r15d, %edi
    movl $30, %esi
    movl $37, %eax               // kill(parent, SIGUSR1)
    syscall
    jc .Lbad
.Lexit:
    xorl %edi, %edi
    movl $1, %eax
    syscall
.Lbad:
    ud2

.Lhandler:
    pushfq
    popq %rax
    testl $0x400, %eax           // handler entered with DF clear
    jnz .Lbad
    cmpl $30, %edi
    jne .Lbad
    cmpl $30, (%rsi)
    jne .Lbad
    cmpq $0x123, 48(%rdx)        // ucontext_t.uc_mcontext.mc_rcx
    jne .Lbad
    cmpq $0x456, 104(%rdx)       // mc_r11
    jne .Lbad
    testl $0x400, 192(%rdx)      // interrupted DF set
    jz .Lbad
    cmpq %r12, 112(%rdx)
    jne .Lbad
    cmpq %r12, 400(%rdx)         // XMM0
    jne .Lbad
    cmpq %r12, 640(%rdx)         // XMM15
    jne .Lbad
    movq 200(%rdx), %rax         // interrupted RSP
    movq $1, 32(%rax)
    pxor %xmm15, %xmm15
    pxor %xmm0, %xmm0
    xorl %r12d, %r12d
    xorl %ecx, %ecx
    xorl %r11d, %r11d
    retq
.Lmessage:
    .ascii "REGISTERS_OK\n"
    .long .Lspin - .Lstart
