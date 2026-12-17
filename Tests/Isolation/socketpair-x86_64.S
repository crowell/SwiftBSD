// FreeBSD ring 3 counterpart of socketpair-arm64.S.
.text
.Lstart:
.macro checked number, result
    mov $\number, %eax
    syscall
    jc .Lbad
    cmp $\result, %rax
    jne .Lbad
.endm
.macro close_fd fd
    mov \fd, %edi
    checked 6, 0
.endm
.macro send_word fd, word
    mov \fd, %edi
    lea \word(%rip), %rsi
    mov $4, %edx
    checked 4, 4
.endm
.macro receive_word fd, word
    mov \fd, %edi
    lea 8(%r14), %rsi
    mov $4, %edx
    checked 3, 4
    mov 8(%r14), %eax
    cmp \word(%rip), %eax
    jne .Lbad
.endm

    mov $RW_PAGE, %r14d
    mov $1, %edi                // AF_UNIX
    mov $1, %esi                // SOCK_STREAM
    xor %edx, %edx
    mov %r14, %r10              // int sv[2]
    checked 135, 0              // socketpair
    mov (%r14), %r12d
    mov 4(%r14), %r13d
    cmp $3, %r12d
    jl .Lbad
    cmp $3, %r13d
    jl .Lbad
    cmp %r12d, %r13d
    je .Lbad

    mov $2, %eax                // fork
    syscall
    jc .Lbad
    test %eax, %eax
    jnz .Lparent
    close_fd %r12d
    receive_word %r13d, .Lping
    send_word %r13d, .Lpong
    close_fd %r13d
    mov $37, %edi
    jmp .Lexit

.Lparent:
    mov %eax, %ebx
    close_fd %r13d
    send_word %r12d, .Lping
    receive_word %r12d, .Lpong
    mov %r12d, %edi
    lea 8(%r14), %rsi
    mov $4, %edx
    checked 3, 0                // EOF after the peer's last close
    close_fd %r12d

    mov %ebx, %edi
    lea 8(%r14), %rsi
    xor %edx, %edx
    xor %r10d, %r10d
    mov $7, %eax                // wait4(child, &status, 0, NULL)
    syscall
    jc .Lbad
    cmp %ebx, %eax
    jne .Lbad
    cmpl $(37 << 8), 8(%r14)
    jne .Lbad

    mov $1, %edi
    lea .Lmessage(%rip), %rsi
    mov $14, %edx
    checked 4, 14
    xor %edi, %edi
.Lexit:
    mov $1, %eax
    syscall
.Lbad:
    ud2
.Lping:
    .ascii "PING"
.Lpong:
    .ascii "PONG"
.Lmessage:
    .ascii "SOCKETPAIR_OK\n"
    .long .Lbad - .Lstart
