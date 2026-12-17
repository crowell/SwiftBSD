// Test-only ring 3 counterpart of arm64.S. An unexpected return traps with
// UD2, which the host distinguishes from a page protection fault.
.text
.Lstart:
.macro expect_error number, error
    movl $\number, %eax
    syscall
    jnc .Lbad
    cmpq $\error, %rax
    jne .Lbad
.endm

    movl $1, %edi
    movl $SUPERVISOR, %esi
    movl $1, %edx
    expect_error 4, 14           // write from a supervisor address
    movl $1, %edi
    movl $(RW_PAGE + 4095), %esi
    movl $2, %edx
    expect_error 4, 14           // write spanning an unmapped page
    movl $RX_PAGE, %edi
    movl $2, %esi
    expect_error 326, 14         // __getcwd to a read-only page

    xorl %edi, %edi
    movl $4096, %esi
    movl $7, %edx
    movl $0x1002, %r10d
    movl $-1, %r8d
    xorl %r9d, %r9d
    expect_error 477, 22         // anonymous RWX mmap

    movl $1, %edi
    leaq .Lmessage(%rip), %rsi
    movl $17, %edx
    movl $4, %eax
    syscall
    jc .Lbad
    cmpq $17, %rax
    jne .Lbad

    movl $TARGET, %edi
.Laccess:
#if defined(READ_KERNEL)
    movb (%rdi), %al
#elif defined(EXEC_DATA)
    jmp *%rdi
#else
    movb $0, (%rdi)
#endif
.Lbad:
    ud2
.Lmessage:
    .ascii "PROBE_SYSCALL_OK\n"
    .long .Laccess - .Lstart
