// FreeBSD amd64 context switch. UserFrame (Arch/platform.h) normalizes the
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

.macro save_general frame
    pushq %rax
    movq \frame(%rip), %rax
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


// The static worker limit makes four small copies of the trap gates
// possible. A syscall starts with only user-controlled registers and a
// user stack. Each CPU's LSTAR and IDT point directly to its own gates,
// with private RIP-relative save areas, GDT, TSS and exception stacks.
// No user-controlled segment base is consulted on kernel entry.
.irp cpu,0,1,2,3
.text
initialize_user_\cpu:
    // Match the bootstrap GDT and append a 64-bit task-state segment.
    leaq tss_\cpu(%rip), %rax
    movw %ax, tss_descriptor_\cpu+2(%rip)
    shrq $16, %rax
    movb %al, tss_descriptor_\cpu+4(%rip)
    movb %ah, tss_descriptor_\cpu+7(%rip)
    shrq $16, %rax
    movl %eax, tss_descriptor_\cpu+8(%rip)
    leaq fault_stack_top_\cpu(%rip), %rax
    movq %rax, tss_\cpu+4(%rip)       // RSP0
    movq %rax, tss_\cpu+36(%rip)      // IST1, including faults during a transition
    leaq timer_stack_top_\cpu(%rip), %rax
    movq %rax, tss_\cpu+44(%rip)      // IST2, independent of the user stack and IST1
    movw $104, tss_\cpu+102(%rip)     // no user I/O permission bitmap
    lgdt gdtr_\cpu(%rip)
    movw $0x28, %ax
    ltr %ax

    leaq idt_\cpu(%rip), %rdi
    leaq exceptions_\cpu(%rip), %rdx
    movl $32, %ecx
1:  gate 1
    addq $16, %rdx
    decl %ecx
    jnz 1b
    // INT3 is a software interrupt. Its gate must be callable from ring 3
    // or the CPU raises #GP with the IDT selector instead of #BP.
    orw $0x6000, idt_\cpu+3*16+4(%rip)
    leaq unexpected_irq_\cpu(%rip), %rdx
    movl $222, %ecx
2:  gate 2
    decl %ecx
    jnz 2b
    // A secondary CPU needs the SMP wakeup IPI even after it installs
    // this complete exception/interrupt table. Keep all other unused
    // vectors fail-closed rather than returning to an empty idle IDT.
    leaq idt_\cpu+253*16(%rip), %rdi
    leaq ap_interrupt(%rip), %rdx
    gate 2
    leaq timer_entry_\cpu(%rip), %rdx
    gate 2                       // 254, one-shot quantum
    leaq spurious_irq_\cpu(%rip), %rdx
    gate 2                       // 255, no EOI
    // A timer IPI can arrive just after a user quantum ends. Idle APs
    // need the same complete table, but vector 254 only acknowledges that
    // late timer; the user table keeps its preemption handler.
    leaq idt_\cpu(%rip), %rsi
    leaq idle_idt_\cpu(%rip), %rdi
    movl $512, %ecx
    rep movsq
    leaq idle_idt_\cpu+254*16(%rip), %rdi
    leaq ap_ack(%rip), %rdx
    gate 2
    lidt idtr_\cpu(%rip)

    movl $0xc0000081, %ecx       // IA32_STAR: SYSCALL CS=8, SS=16
    movl $0x00100008, %edx
    xorl %eax, %eax
    wrmsr
    movl $0xc0000082, %ecx       // IA32_LSTAR
    leaq syscall_entry_\cpu(%rip), %rax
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

run_user_\cpu:
    pushq %rbx
    pushq %rbp
    pushq %r12
    pushq %r13
    pushq %r14
    pushq %r15
    movq %rsp, kernel_sp_\cpu(%rip)
    movq %rdi, current_frame_\cpu(%rip)
    fxsave64 kernel_fx_\cpu(%rip)

    // FXSAVE needs 16-byte alignment. UserFrame guarantees only 8 bytes.
    leaq VECTORS(%rdi), %rsi
    leaq user_fx_\cpu(%rip), %rdi
    movl $64, %ecx
    rep movsq
    movq current_frame_\cpu(%rip), %rdi
    cmpq $0, HAS_FX(%rdi)
    jne 1f
    movw $0x037f, user_fx_\cpu(%rip)    // default x87 control word
    movl $0x1f80, user_fx_\cpu+24(%rip) // default MXCSR
1:  fxrstor64 user_fx_\cpu(%rip)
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
    lidt user_idtr_\cpu(%rip)
    call x86_arm_quantum
    orl $0x200, %esi
2:
    pushq $0x1b
    pushq SP(%rdi)
    movq FLAGS(%rdi), %rax
    // Preserve TF for ptrace single stepping. #DB clears it in the saved
    // frame before the debugger resumes the child.
    andl $0x0dd5, %eax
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

spurious_irq_\cpu:
    iretq
unexpected_irq_\cpu:
    ud2                          // fail closed on the separate fault stack
timer_entry_\cpu:
    cld                          // hardware already masked IF
    cmpq $0x23, 8(%rsp)
    jne unexpected_irq_\cpu
    cmpq $0x1b, 32(%rsp)
    jne unexpected_irq_\cpu
    save_general current_frame_\cpu
    movq %rcx, 104(%rax)         // asynchronous trap preserves RCX and R11
    movq %r11, 112(%rax)
    movq (%rsp), %rcx
    movq %rcx, PC(%rax)
    movq 16(%rsp), %rcx
    movq %rcx, FLAGS(%rax)
    movq 24(%rsp), %rdx
    movq kernel_sp_\cpu(%rip), %rsp
    movq $-1, %r8                // run_user returns UINT64_MAX on preemption
    jmp save_context_\cpu

syscall_entry_\cpu:
    // SYSCALL masks IF but leaves RSP entirely user-controlled.
    movq %rsp, user_sp_\cpu(%rip)
    movq kernel_sp_\cpu(%rip), %rsp
    save_general current_frame_\cpu
    movq $0, 104(%rax)           // SYSCALL clobbers RCX and R11
    movq $0, 112(%rax)
    movq %rcx, PC(%rax)
    movq %r11, FLAGS(%rax)
    movq user_sp_\cpu(%rip), %rdx
    xorl %r8d, %r8d              // run_user returns 0 for a syscall
save_context_\cpu:
    movq %rdx, SP(%rax)
    // Reject noncanonical return addresses before they reach ring 0 IRETQ.
    orq PC(%rax), %rdx
    shrq $47, %rdx
    jnz bad_stack_\cpu
    fxsave64 user_fx_\cpu(%rip)
    movq $1, HAS_FX(%rax)
    leaq VECTORS(%rax), %rdi
    leaq user_fx_\cpu(%rip), %rsi
    movl $64, %ecx
    rep movsq
    jmp resume_kernel_\cpu
bad_stack_\cpu:
    movabsq $0x800000000000000c, %r8 // #SS
resume_kernel_\cpu:
    cmpl $0, x86_quantum_ticks(%rip)
    je 1f
    call x86_stop_quantum
    lidt idtr_\cpu(%rip)
1:
    fxrstor64 kernel_fx_\cpu(%rip)
    movq current_frame_\cpu(%rip), %rdi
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
exceptions_\cpu:
.irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
    .if !((\n == 8) || (\n >= 10 && \n <= 14) || (\n == 17) || (\n == 21) || (\n == 29) || (\n == 30))
        pushq $0
    .endif
    pushq $\n
    jmp fault_\cpu
    .p2align 4
.endr
fault_\cpu:
    cld
    // Every user exception must preserve a debugger-visible register
    // frame. In particular #BP and #DB cannot reuse the last syscall's
    // saved GPRs, and a recoverable #PF must retry the same instruction.
    cmpq $0x23, 24(%rsp)
    jne fatal_fault_\cpu
    cmpq $0x1b, 48(%rsp)
    jne fatal_fault_\cpu
    save_general current_frame_\cpu
    movq %rcx, 104(%rax)
    movq %r11, 112(%rax)
    xorl %edx, %edx
    cmpq $14, (%rsp)
    jne 1f
    movq %cr2, %rdx
1:
    movq %rdx, FAR(%rax)
    movq 16(%rsp), %rcx
    movq %rcx, PC(%rax)
    movq 32(%rsp), %rcx
    movq %rcx, FLAGS(%rax)
    movq 40(%rsp), %rdx
    movq 8(%rsp), %r8
    shlq $8, %r8
    orq (%rsp), %r8
    btsq $63, %r8
    movq kernel_sp_\cpu(%rip), %rsp
    jmp save_context_\cpu
fatal_fault_\cpu:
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
1:
    andq $-16, %rsp
    call kernel_fault
    jmp power_off

.data
.p2align 4
gdt_\cpu:
    .quad 0, 0x00af9b000000ffff, 0x00cf93000000ffff
    .quad 0x00cff3000000ffff, 0x00affb000000ffff
tss_descriptor_\cpu:
    .quad 0x0000890000000067, 0
gdtr_\cpu:
    .word gdtr_\cpu - gdt_\cpu - 1
    .quad gdt_\cpu
idtr_\cpu:
    .word 32 * 16 - 1
    .quad idt_\cpu
user_idtr_\cpu:
    .word 256 * 16 - 1
    .quad idt_\cpu
idle_idtr_\cpu:
    .word 256 * 16 - 1
    .quad idle_idt_\cpu

.bss
.p2align 4
tss_\cpu:           .zero 104
kernel_sp_\cpu:     .zero 8
user_sp_\cpu:       .zero 8
current_frame_\cpu: .zero 8
.p2align 4
idt_\cpu:           .zero 256 * 16
idle_idt_\cpu:      .zero 256 * 16
kernel_fx_\cpu:     .zero 512
user_fx_\cpu:       .zero 512
fault_stack_\cpu:   .zero 16384
fault_stack_top_\cpu:
timer_stack_\cpu:   .zero 4096
timer_stack_top_\cpu:
.endr

.global initialize_user, run_user
.set initialize_user, initialize_user_0
.set run_user, run_user_0

// An AP must have a complete private IDT before the idle loop enables IF.
// The timer is initialized separately after the BSP calibrates it.
.text
.global smp_idle_init
smp_idle_init:
    push %rbx
    cmp $1, %edi
    jb 1f
    cmp $3, %edi
    ja 1f
    mov %edi, %ebx
    call *user_init(,%rbx,8)
    mov %ebx, %edi
    call smp_idle_idt
    mov $1, %eax
    pop %rbx
    ret
1:  xor %eax, %eax
    pop %rbx
    ret

// A completed user job restores the narrow kernel IDT. Before an AP
// enables IF in its idle loop, restore its private full interrupt table.
.global smp_idle_idt
smp_idle_idt:
    cmp $1, %edi
    jb 1f
    cmp $3, %edi
    ja 1f
    mov idle_full_idtr(,%rdi,8), %rax
    lidt (%rax)
1:  ret

// These entry points run as jobs on a secondary CPU, with IF clear. The
// BSP completes timer calibration before asking any AP to enter ring 3.
.text
.global smp_user_init, smp_user_run
smp_user_init:
    push %rbx
    mov %rdi, %rbx
    call smp_cpu_id
    cmp %rbx, %rax
    jne 9f
    dec %eax
    cmp $2, %eax
    ja 9f
    cmpb $0, user_online(%rbx)
    jne 8f
    call x86_worker_timer
    test %eax, %eax
    jz 9f
    // The AP installed its private GDT, TSS and complete IDT before
    // publishing AP_ONLINE. Repeating LTR here would address a busy TSS.
    movb $1, user_online(%rbx)
8:  mov $1, %eax
    pop %rbx
    ret
9:  xor %eax, %eax
    pop %rbx
    ret

smp_user_run:
    // Only the BSP changes PTEs, after all participants have returned.
    // Reload CR3 to pick up its changes before the next user instruction.
    // The worker's own ID selects its gates even if the argument is stale.
    // smp_cpu_id uses CPUID, which overwrites the job's root in RDX.
    push %rdi
    push %rsi
    push %rdx
    call smp_cpu_id
    pop %rdx
    pop %rsi
    pop %rdi
    cmp %rsi, %rax
    jne 9f
    cmp $3, %eax
    ja 9f
    test %eax, %eax
    jz 2f                       // CPU 0 already initialized by boot
    cmpb $1, user_online(%rax)
    jne 9f
2:  mov %cr3, %rcx
    test %rdx, %rdx
    jz 1f
    // The private kernel stack and kernel identity mappings exist in both
    // roots. Save the dispatcher root once per job. Swift's bounded worker
    // handlers use physical pages and never the BSP's mutable user alias.
    // Keep the worker root installed until smp_user_finish after join.
    mov %rcx, worker_kernel_cr3(,%rax,8)
    mov %rdx, %cr3
    jmp *user_entry(,%rax,8)
1:  mov %rcx, %cr3
    jmp *user_entry(,%rax,8)
9:  mov $-1, %rax
    ret

// Only the first user entry in a job needs the BSP's fresh translations.
// The BSP cannot edit page tables before joining this worker. All retries
// stay under the same root, including independent-process workers.
.global smp_user_retry
smp_user_retry:
    jmp *user_entry(,%rsi,8)

// The job is complete before the dispatcher may mutate its process tables.
// Restore the original root before returning to the AP command loop.
.global smp_user_finish
smp_user_finish:
    cmp $3, %rdi
    ja 9f
    mov %cr3, %rdx
    cmp %rsi, %rdx
    jne 9f
    mov worker_kernel_cr3(,%rdi,8), %rax
    test %rax, %rax
    jz 9f
    movq $0, worker_kernel_cr3(,%rdi,8)
    mov %rax, %cr3
    ret
9:  ud2

.bss
user_online: .zero 4
.balign 8
worker_kernel_cr3: .zero 32
.section .rodata,"a",@progbits
.balign 8
user_init: .quad 0, initialize_user_1, initialize_user_2, initialize_user_3
user_entry: .quad run_user_0, run_user_1, run_user_2, run_user_3
idle_full_idtr: .quad 0, idle_idtr_1, idle_idtr_2, idle_idtr_3
.section .note.GNU-stack,"",@progbits
