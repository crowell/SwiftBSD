// FreeBSD amd64 on a single CPU. UserFrame (Arch/platform.h) normalizes the
// syscall arguments into x0..x5, the number/result into x8, and CF into
// pstate bit 0. The kernel and user share page tables, never a stack.
.set SP,      248
.set PC,      256
.set FLAGS,   264
.set TLS,     272
.set HAS_FX,  280
.set USER_GS, 288                // UserFrame.fpsr on amd64
.set FAR,     296
.set VECTORS, 304
.set FSBASE, 0xc0000100
.set GSBASE, 0xc0000101

.macro gate ist
    movq %rdx, %rax
    movw %ax, (%rdi)
    movw $8, 2(%rdi)
    movw $(0x8e00 + \ist), 4(%rdi) // ring 0 interrupt gate
    shrq $16, %rax
    movw %ax, 6(%rdi)
    shrq $16, %rax
    movl %eax, 8(%rdi)
    addq $16, %rdi
.endm

.text
.global initialize_user
initialize_user:
    // Match the bootstrap GDT and append a 64-bit task-state segment.
    leaq tss(%rip), %rax
    movw %ax, tss_descriptor+2(%rip)
    shrq $16, %rax
    movb %al, tss_descriptor+4(%rip)
    movb %ah, tss_descriptor+7(%rip)
    shrq $16, %rax
    movl %eax, tss_descriptor+8(%rip)
    leaq fault_stack_top(%rip), %rax
    movq %rax, tss+4(%rip)       // RSP0
    movq %rax, tss+36(%rip)      // IST1, including faults during a transition
    leaq timer_stack_top(%rip), %rax
    movq %rax, tss+44(%rip)      // IST2, independent of the user stack and IST1
    movw $104, tss+102(%rip)     // no user I/O permission bitmap
    lgdt gdtr(%rip)
    movw $0x28, %ax
    ltr %ax

    leaq idt(%rip), %rdi
    leaq exceptions(%rip), %rdx
    movl $32, %ecx
1:  gate 1
    addq $16, %rdx
    decl %ecx
    jnz 1b
    leaq unexpected_irq(%rip), %rdx
    movl $222, %ecx
2:  gate 2
    decl %ecx
    jnz 2b
    leaq timer_entry(%rip), %rdx
    gate 2                       // 254, one-shot quantum
    leaq spurious_irq(%rip), %rdx
    gate 2                       // 255, no EOI
    lidt idtr(%rip)

    movl $0xc0000081, %ecx       // IA32_STAR: SYSCALL CS=8, SS=16
    movl $0x00100008, %edx
    xorl %eax, %eax
    wrmsr
    movl $0xc0000082, %ecx       // IA32_LSTAR
    leaq syscall_entry(%rip), %rax
    movq %rax, %rdx
    shrq $32, %rdx
    wrmsr
    movl $0xc0000084, %ecx       // IA32_FMASK: TF, IF, DF, IOPL, NT, AC
    xorl %edx, %edx
    movl $0x47700, %eax
    wrmsr
    movl $0xc0000080, %ecx       // enable EFER.SCE, preserving LME and NXE
    rdmsr
    orl $1, %eax
    wrmsr
    movl $GSBASE, %ecx
    xorl %edx, %edx
    xorl %eax, %eax
    wrmsr
    ret

.global run_user
run_user:
    pushq %rbx
    pushq %rbp
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %rsp, kernel_sp(%rip)
    movq %rdi, current_frame(%rip)
    fxsave64 kernel_fx(%rip)

    // FXSAVE needs 16-byte alignment. UserFrame guarantees only 8 bytes.
    leaq VECTORS(%rdi), %rsi
    leaq user_fx(%rip), %rdi
    movl $64, %ecx
    rep movsq
    movq current_frame(%rip), %rdi
    cmpq $0, HAS_FX(%rdi)
    jne 1f
    movw $0x037f, user_fx(%rip)    // default x87 control word
    movl $0x1f80, user_fx+24(%rip) // default MXCSR
1:  fxrstor64 user_fx(%rip)
    movw $0x1b, %ax
    movw %ax, %ds
    movw %ax, %es
    xorl %eax, %eax
    movw %ax, %fs
    movw %ax, %gs
    movq TLS(%rdi), %rax
    movq %rax, %rdx
    shrq $32, %rdx
    movl $FSBASE, %ecx
    wrmsr

    // FSGSBASE stays disabled. A zero frame uses the kernel's zero
    // GSBASE and avoids two extra WRMSRs on ordinary syscalls.
    movq USER_GS(%rdi), %rax
    testq %rax, %rax
    jz 3f
    movq %rax, %rdx
    shrq $32, %rdx
    movl $GSBASE, %ecx
    wrmsr
3:
    // IF is under kernel control. Only the final IRETQ may enable it.
    movl $2, %esi
    cmpl $0, x86_quantum_ticks(%rip)
    je 2f
    lidt user_idtr(%rip)
    call x86_arm_quantum
    orl $0x200, %esi
2:
    pushq $0x1b
    pushq SP(%rdi)
    movq FLAGS(%rdi), %rax
    andl $0x0cd5, %eax
    orl %esi, %eax
    pushq %rax
    pushq $0x23
    pushq PC(%rdi)
    movq 8(%rdi), %rsi
    movq 16(%rdi), %rdx
    movq 24(%rdi), %r10
    movq 32(%rdi), %r8
    movq 40(%rdi), %r9
    movq 48(%rdi), %rbx
    movq 56(%rdi), %rbp
    movq 64(%rdi), %rax
    movq 72(%rdi), %r12
    movq 80(%rdi), %r13
    movq 88(%rdi), %r14
    movq 96(%rdi), %r15
    movq 104(%rdi), %rcx
    movq 112(%rdi), %r11
    movq (%rdi), %rdi
    iretq

.macro save_general
    pushq %rax
    movq current_frame(%rip), %rax
    movq %rdi, (%rax)
    movq %rsi, 8(%rax)
    movq %rdx, 16(%rax)
    movq %r10, 24(%rax)
    movq %r8, 32(%rax)
    movq %r9, 40(%rax)
    movq %rbx, 48(%rax)
    movq %rbp, 56(%rax)
    popq 64(%rax)
    movq %r12, 72(%rax)
    movq %r13, 80(%rax)
    movq %r14, 88(%rax)
    movq %r15, 96(%rax)
.endm

spurious_irq:
    iretq
unexpected_irq:
    ud2                          // fail closed on the separate fault stack
timer_entry:
    cld                          // hardware already masked IF
    cmpq $0x23, 8(%rsp)
    jne unexpected_irq
    cmpq $0x1b, 32(%rsp)
    jne unexpected_irq
    save_general
    movq %rcx, 104(%rax)         // asynchronous trap preserves RCX and R11
    movq %r11, 112(%rax)
    movq (%rsp), %rcx
    movq %rcx, PC(%rax)
    movq 16(%rsp), %rcx
    movq %rcx, FLAGS(%rax)
    movq 24(%rsp), %rdx
    movq kernel_sp(%rip), %rsp
    movq $-1, %r8                // run_user returns UINT64_MAX on preemption
    jmp save_context

syscall_entry:
    // SYSCALL masks IF but leaves RSP entirely user-controlled.
    movq %rsp, user_sp(%rip)
    movq kernel_sp(%rip), %rsp
    save_general
    movq $0, 104(%rax)           // SYSCALL clobbers RCX and R11
    movq $0, 112(%rax)
    movq %rcx, PC(%rax)
    movq %r11, FLAGS(%rax)
    movq user_sp(%rip), %rdx
    xorl %r8d, %r8d              // run_user returns 0 for a syscall
save_context:
    movq %rdx, SP(%rax)
    // Reject noncanonical return addresses before they reach ring 0 IRETQ.
    orq PC(%rax), %rdx
    shrq $47, %rdx
    jnz bad_stack
    fxsave64 user_fx(%rip)
    movq $1, HAS_FX(%rax)
    leaq VECTORS(%rax), %rdi
    leaq user_fx(%rip), %rsi
    movl $64, %ecx
    rep movsq
    jmp resume_kernel
bad_stack:
    movabsq $0x800000000000000c, %r8 // #SS
resume_kernel:
    cmpl $0, x86_quantum_ticks(%rip)
    je 1f
    call x86_stop_quantum
    lidt idtr(%rip)
1:
    fxrstor64 kernel_fx(%rip)
    movq current_frame(%rip), %rdi
    cmpq $0, USER_GS(%rdi)
    je 2f
    // Loading a segment selector can reset its hidden base. Capture
    // the actual user value before restoring the kernel's null GS.
    movl $GSBASE, %ecx
    rdmsr
    shlq $32, %rdx
    orq %rax, %rdx
    movq %rdx, USER_GS(%rdi)
    xorl %edx, %edx
    xorl %eax, %eax
    wrmsr
2:
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movl $FSBASE, %ecx
    xorl %edx, %edx
    xorl %eax, %eax
    movw %ax, %fs
    movw %ax, %gs
    wrmsr
    movq %r8, %rax
    popq %r15
    popq %r14
    popq %r13
    popq %r12
    popq %rbp
    popq %rbx
    ret

// Normalize CPU exceptions to vector, error, RIP, CS, RFLAGS, RSP, SS.
.p2align 4
exceptions:
.irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    .if !((\n == 8) || (\n >= 10 && \n <= 14) || (\n == 17) || (\n == 21) || (\n == 29) || (\n == 30))
        pushq $0
    .endif
    pushq $\n
    jmp fault
    .p2align 4
.endr
fault:
    cld
    // #PF from a user write may resume at the faulting instruction.
    // Save all registers before decoding its error code or reading CR2.
    cmpq $14, (%rsp)
    jne fatal_fault
    cmpq $0x23, 24(%rsp)
    jne fatal_fault
    cmpq $0x1b, 48(%rsp)
    jne fatal_fault
    save_general
    movq %rcx, 104(%rax)
    movq %r11, 112(%rax)
    movq %cr2, %rdx
    movq %rdx, FAR(%rax)
    movq 16(%rsp), %rcx
    movq %rcx, PC(%rax)
    movq 32(%rsp), %rcx
    movq %rcx, FLAGS(%rax)
    movq 40(%rsp), %rdx
    movq 8(%rsp), %r8
    shlq $8, %r8
    orq $14, %r8
    btsq $63, %r8
    movq kernel_sp(%rip), %rsp
    jmp save_context
fatal_fault:
    movq 8(%rsp), %rdi
    shlq $8, %rdi
    orq (%rsp), %rdi
    btsq $63, %rdi       // distinguish #DE (vector zero) from SYSCALL
    movq 16(%rsp), %rsi
    xorl %edx, %edx
    cmpq $14, (%rsp)
    jne 1f
    movq %cr2, %rdx
    btsq $62, %rdi       // incomplete frame, never retry this #PF
1:  testb $3, 24(%rsp)
    jz kernel_exception
    movq current_frame(%rip), %rax
    movq %rsi, PC(%rax)
    movq %rdx, FAR(%rax)
    movq %rdi, %r8
    movq kernel_sp(%rip), %rsp
    jmp resume_kernel
kernel_exception:
    andq $-16, %rsp
    call kernel_fault
    jmp power_off

.data
.p2align 4
gdt:
    .quad 0, 0x00af9b000000ffff, 0x00cf93000000ffff
    .quad 0x00cff3000000ffff, 0x00affb000000ffff
tss_descriptor:
    .quad 0x0000890000000067, 0
gdtr:
    .word gdtr - gdt - 1
    .quad gdt
idtr:
    .word 32 * 16 - 1
    .quad idt
user_idtr:
    .word 256 * 16 - 1
    .quad idt

.bss
.p2align 4
tss:           .zero 104
kernel_sp:     .zero 8
user_sp:       .zero 8
current_frame: .zero 8
.p2align 4
idt:           .zero 256 * 16
kernel_fx:     .zero 512
user_fx:       .zero 512
fault_stack:   .zero 16384
fault_stack_top:
timer_stack:   .zero 4096
timer_stack_top:
.section .note.GNU-stack,"",@progbits
