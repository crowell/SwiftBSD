// Run the pre-boot filesystem pass on the reserved kernel stack. EFI's
// application stack can be smaller than a single ZFS record.
.text
.global on_boot_stack
on_boot_stack:
#if defined(__x86_64__)
    pushq %rbp
    movq %rsp, %rbp
    movq %rcx, %rsp
    subq $32, %rsp
    movq %r8, %rcx
    call *%rdx
    movq %rbp, %rsp
    popq %rbp
    ret
#else
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    mov sp, x0
    mov x0, x2
    blr x1
    mov sp, x29
    ldp x29, x30, [sp], #16
    ret
#endif
