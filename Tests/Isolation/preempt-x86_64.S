.text
.Lstart:
    mov $2, %eax
    syscall
    jc .Lbad
    test %eax, %eax
    jnz .Lparent
    mov $1, %edi
    lea .Lmessage(%rip), %rsi
    mov $13, %edx
    mov $4, %eax
    syscall
    jc .Lbad
.Lspin:
    jmp .Lspin
.Lparent:
    mov %eax, %ebx
    lea .Ldelay(%rip), %rdi
    xor %esi, %esi
    mov $240, %eax
    syscall
    jc .Lbad
    mov %ebx, %edi
    mov $9, %esi
    mov $37, %eax
    syscall
    jc .Lbad
    mov %ebx, %edi
    mov $RW_PAGE, %esi
    xor %edx, %edx
    xor %r10d, %r10d
    mov $7, %eax
    syscall
    jc .Lbad
    cmp %eax, %ebx
    jne .Lbad
    cmpl $9, RW_PAGE
    jne .Lbad
    xor %edi, %edi
    mov $1, %eax
    syscall
.Lbad:
    ud2
.Lmessage:
    .ascii "SPIN_STARTED\n"
    .balign 8
.Ldelay:
    .quad 0, 100000000
    .long .Lspin - .Lstart
