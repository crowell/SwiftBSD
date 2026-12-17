// Test-only EL0 fixture. The host accepts only the precise permission fault
// after all syscall checks pass. Any failed check traps separately with BRK.
.text
.Lstart:
.macro expect_error number, error
    mov x8, #\number
    svc #0
    b.cc .Lbad
    cmp x0, #\error
    b.ne .Lbad
.endm

    mov x0, #1
    ldr x1, =SUPERVISOR
    mov x2, #1
    expect_error 4, 14           // write from a supervisor address
    mov x0, #1
    ldr x1, =RW_PAGE + 4095
    mov x2, #2
    expect_error 4, 14           // write spanning an unmapped page
    ldr x0, =RX_PAGE
    mov x1, #2
    expect_error 326, 14         // __getcwd to a read-only page

    mov x0, #0
    mov x1, #4096
    mov x2, #7
    mov x3, #0x1002
    mov x4, #-1
    mov x5, #0
    expect_error 477, 22         // anonymous RWX mmap

    mov x0, #1
    adr x1, .Lmessage
    mov x2, #17
    mov x8, #4
    svc #0
    b.cs .Lbad
    cmp x0, #17
    b.ne .Lbad

    ldr x1, =TARGET
.Laccess:
#if defined(READ_KERNEL)
    ldrb w0, [x1]
#elif defined(EXEC_DATA)
    br x1
#else
    strb wzr, [x1]
#endif
.Lbad:
    brk #0
.Lmessage:
    .ascii "PROBE_SYSCALL_OK\n"
    .ltorg
    .long .Laccess - .Lstart
