// QEMU TCG application processors. The boot CPU schedules user rounds
// and syscall dispatch. Join each job before reclaiming any of its input.
// An idle AP sleeps in HLT, with only its local wakeup IPI unmasked.
.set AP_MAX, 4
.set AP_STACK, 524288
.set AP_WAKE, 0xfd
.set AP_STATE, 0                 // 0=idle 1=published 2=completed
.set AP_ID, 4                    // physical local APIC ID
.set AP_WORK, 8
.set AP_ARGS, 16
.set AP_RESULT, 48
.set AP_ONLINE, 56
.set AP_NOTIFIED, 60
.set AP_STRIDE, 64

.text
// Called while the loader's temporary identity map covers conventional
// memory. BIOS has finished using the 0x10000 EDD bounce buffer; EFI has
// explicitly reserved a page (BootConsole.ap_page) or supplied zero.
.global x86_prepare_ap
x86_prepare_ap:
    push %rbx
    mov $0x10000, %ebx
    test %rdi, %rdi
    jz 1f
    mov 40(%rdi), %rbx
1:  cmp $0x1000, %rbx
    jb 9f
    cmp $0x9f000, %rbx
    ja 9f
    test $4095, %ebx
    jnz 9f
    call x86_tcg_features
    and $0x10200, %eax           // hardware APIC and PAT
    cmp $0x10200, %eax
    jne 9f

    // EFI selected enabled, healthy processors before ExitBootServices.
    // A count alone cannot identify which CPUs to target when the APIC
    // IDs have gaps. Keep the TCG gate above even for a valid handoff.
    test %rdi, %rdi
    jz ap_bios_count
    mov %ebx, %r8d
    mov $1, %eax
    cpuid
    shr $24, %ebx
    cmp 52(%rdi), %bl           // actual BSP agrees with firmware
    jne 9f
    mov %r8d, %ebx
    mov 48(%rdi), %ecx
    cmp $2, %ecx
    jb 9f
    cmp $AP_MAX, %ecx
    ja 9f
    xor %edx, %edx
2:  movzbl 52(%rdi,%rdx), %eax
    mov %dl, ap_indices(%rax)
    mov %edx, %esi
    shl $6, %esi
    mov %eax, ap_slots+AP_ID(%rsi)
    inc %edx
    cmp %ecx, %edx
    jb 2b
    movb $1, ap_directed(%rip)
    jmp ap_copy

    // fw_cfg signature and FW_CFG_NB_CPUS, little endian. This is the
    // populated count, not an assumption about dense physical APIC IDs.
ap_bios_count:
    mov $0x510, %dx
    xor %eax, %eax
    outw %ax, %dx
    inc %dx
    .irp ch,0x51,0x45,0x4d,0x55
        inb %dx, %al
        cmp $\ch, %al
        jne 9f
    .endr
    dec %dx
    mov $5, %ax
    outw %ax, %dx
    inc %dx
    inb %dx, %al
    movzbl %al, %ecx
    inb %dx, %al
    test %al, %al
    jne 9f
    cmp $2, %ecx
    jb 9f
    mov $AP_MAX, %eax
    cmp %eax, %ecx
    cmova %eax, %ecx
ap_copy:
    mov %ecx, ap_target(%rip)
    mov %ebx, %edi
    shr $12, %ebx
    mov %ebx, ap_vector(%rip)
    lea ap_trampoline(%rip), %rsi
    mov $(ap_trampoline_end-ap_trampoline), %ecx
    rep movsb
9:  pop %rbx
    ret

// Only these instructions execute in low memory. With the flat GDT and
// PE enabled a far jump can enter the identity-mapped kernel directly.
.code16
ap_trampoline:
    cli
    cld
    mov %cs, %ax
    mov %ax, %ds
    lgdtl (ap_gdtr-ap_trampoline)
    mov %cr0, %eax
    or $1, %eax
    mov %eax, %cr0
    ljmpl $0x18, $ap_protected
ap_gdtr:
    .word 31
    .long ap_gdt
ap_trampoline_end:

.code32
ap_protected:
    mov $0x10, %ax
    mov %ax, %ds
    mov %ax, %es
    mov %ax, %ss
    mov $0x620, %eax             // PAE, OSFXSR, OSXMMEXCPT
    mov %eax, %cr4
    mov ap_root, %eax
    mov %eax, %cr3
    mov $0xc0000080, %ecx
    rdmsr
    or $0x900, %eax              // EFER.LME | EFER.NXE
    wrmsr
    mov $0x80010033, %eax        // enable caching, WP, MP, NE, PE, PG
    mov %eax, %cr0
    ljmpl $8, $ap_long

.code64
ap_long:
    cmpb $0, ap_directed(%rip)
    je ap_bios_slot
    mov $1, %eax
    cpuid
    shr $24, %ebx
    movzbl ap_indices(%rbx), %ebp
    test %ebp, %ebp
    jz ap_park
    jmp ap_stack
ap_bios_slot:
    mov $1, %ebp
    lock xaddl %ebp, ap_next(%rip)
ap_stack:
    cmp ap_target(%rip), %ebp
    jae ap_park
    mov %ebp, %esp
    imul $AP_STACK, %esp
    add $ap_stacks, %esp
    mov %ebp, %ebx
    shl $6, %ebx
    add $ap_slots, %ebx
    fninit
    ldmxcsr ap_mxcsr(%rip)
    // Establish the private fault stacks and full idle IDT before touching
    // the local APIC. An NMI during APIC setup must have a valid gate.
    mov %ebp, %edi
    call smp_idle_init
    test %eax, %eax
    jz ap_park
    mov $0x1b, %ecx
    rdmsr
    test %edx, %edx
    jnz ap_park
    mov %eax, %esi
    and $0xfffff800, %esi
    cmp $0xfee00800, %esi
    jne ap_park
    mov ap_mmio(%rip), %rdi
    test %rdi, %rdi
    jz 1f
    test $0x400, %eax
    jnz ap_park
    mov 0x20(%rdi), %eax
    shr $24, %eax
    movl $0xe0, 0x80(%rdi)
    movl $0x1ff, 0xf0(%rdi)
    jmp 2f
1:  or $0x400, %eax              // match BSP x2APIC mode
    wrmsr
    mov $0x808, %ecx
    mov $0xe0, %eax
    wrmsr
    mov $0x80f, %ecx
    mov $0x1ff, %eax
    wrmsr
    mov $0x802, %ecx
    rdmsr
2:  cmp $255, %eax
    ja ap_park
    cmpb $0, ap_directed(%rip)
    je 3f
    cmp AP_ID(%rbx), %eax
    jne ap_park
    jmp 4f
3:
    mov %eax, AP_ID(%rbx)
    mov %bpl, ap_indices(%rax)
4:  mov %ebp, %edi
    call ap_set_aux
    movl $1, AP_ONLINE(%rbx)

ap_idle:
    mov %ebp, %edi
    call smp_idle_idt
    sti
    hlt                          // STI interrupt shadow prevents a lost wakeup
    cli
    // A late local timer interrupt from a preceding user quantum can
    // arrive here. Only consume a job after its wakeup IPI was serviced.
    cmpl $1, AP_NOTIFIED(%rbx)
    jne ap_idle
    movl $0, AP_NOTIFIED(%rbx)
    cmpl $1, AP_STATE(%rbx)
    jne ap_idle
    // x86 TSO: the aligned state load acquires the work and arguments.
    mov ap_stack_top(,%rbp,8), %rax
    test %rax, %rax
    jz 1f
    mov %rax, %rsp
1:  mov AP_ARGS(%rbx), %rdi
    mov AP_ARGS+8(%rbx), %rsi
    mov AP_ARGS+16(%rbx), %rdx
    mov AP_ARGS+24(%rbx), %rcx
    call *AP_WORK(%rbx)
    mov %rax, AP_RESULT(%rbx)
    movl $2, AP_STATE(%rbx)      // release all worker stores to the BSP
    jmp ap_idle
ap_park:
    cli
1:  hlt
    jmp 1b

.global ap_interrupt
ap_interrupt:
    // The wake vector is present in the complete user IDT as well as the
    // bootstrap idle IDT. An IPI must never trust RBX, which may hold a
    // user register or a Swift temporary outside ap_idle. Preserve every
    // register it uses and locate the slot from this CPU's APIC identity.
    push %rax
    push %rbx
    push %rcx
    push %rdx
    mov $1, %eax
    cpuid
    shr $24, %ebx
    movzbl ap_indices(%rbx), %ebx
    test %ebx, %ebx
    jz ap_eoi_saved
    shl $6, %ebx
    movl $1, ap_slots+AP_NOTIFIED(%rbx)
    jmp ap_eoi_saved
.global ap_ack
ap_ack:
    push %rax
    push %rbx
    push %rcx
    push %rdx
ap_eoi_saved:
    mov ap_mmio(%rip), %rax
    test %rax, %rax
    jz 1f
    movl $0, 0xb0(%rax)
    jmp 2f
1:  mov $0x80b, %ecx
    xor %eax, %eax
    xor %edx, %edx
    wrmsr
2:  pop %rdx
    pop %rcx
    pop %rbx
    pop %rax
    iretq

// EAX command, EDX physical ID (ignored with destination shorthand).
// Local APIC MMIO is mapped supervisor-only, UC, after enable_mmu.
ap_send:
    mov ap_mmio(%rip), %rsi
    test %rsi, %rsi
    jz 2f
    mov $65536, %ecx
1:  testl $0x1000, 0x300(%rsi)
    jz 3f
    pause
    loop 1b
    // Do not stall boot on an unresponsive ICR. After registration a
    // directed job is already published, so it cannot be abandoned.
    test $0x700, %eax            // fixed wakeup IPI vs INIT or SIPI
    jz ap_send
    stc
    ret
3:  shl $24, %edx
    mov %edx, 0x310(%rsi)
    mov %eax, 0x300(%rsi)
    clc
    ret
2:  mov $0x830, %ecx
    mfence
    wrmsr
    clc
    ret

// Send startup IPIs only to the firmware-selected workers. BIOS has
// fw_cfg counts but no firmware ID list, so retains all-except-self.
ap_startup:
    cmpb $0, ap_directed(%rip)
    jne 1f
    or $0xc0000, %eax
    xor %edx, %edx
    jmp ap_send
1:  mov %eax, %r8d
    mov $1, %r9d
2:  mov %r9d, %edx
    shl $6, %edx
    mov ap_slots+AP_ID(%rdx), %edx
    mov %r8d, %eax
    call ap_send
    jc 3f
    inc %r9d
    cmp ap_target(%rip), %r9d
    jb 2b
3:  ret

// FreeBSD libsys implements sched_getcpu directly with RDTSCP or
// RDPID where supported. Both instructions read the local IA32_TSC_AUX.
ap_set_aux:
    push %rbx
    mov $0x80000000, %eax
    cpuid
    cmp $0x80000001, %eax
    jb 1f
    mov $0x80000001, %eax
    cpuid
    test $0x08000000, %edx       // RDTSCP
    jnz 2f
1:  xor %eax, %eax
    cpuid
    cmp $7, %eax
    jb 3f
    mov $7, %eax
    xor %ecx, %ecx
    cpuid
    test $0x00400000, %ecx       // RDPID
    jz 3f
2:  mov $0xc0000103, %ecx
    mov %edi, %eax
    xor %edx, %edx
    wrmsr
3:  pop %rbx
    ret

.global smp_start
smp_start:
    mov ap_total(%rip), %eax
    test %eax, %eax
    jnz 9f
    movl $1, ap_total(%rip)
    xor %edi, %edi
    call ap_set_aux
    cmpl $0, ap_vector(%rip)
    je 8f
    mov $0x1b, %ecx
    rdmsr
    test %edx, %edx
    jnz 8f
    mov %eax, %edx
    and $0xfffff900, %edx
    cmp $0xfee00900, %edx        // enabled, BSP, standard LAPIC base
    jne 8f
    test $0x400, %eax
    jnz 1f
    movl $0xfee00000, ap_mmio(%rip)
1:  mov %cr3, %rax
    mov %rax, ap_root(%rip)
    push %rbx
    call clock_frequency
    test %rax, %rax
    jz 7f
    mov %rax, %rbx
    mfence
    mov $0xc500, %eax            // INIT, level asserted
    call ap_startup
    jc 7f
    mov %rbx, %rax
    xor %edx, %edx
    mov $100, %ecx
    div %rcx
    mov %rax, %rdi
    call clock_ticks
    add %rax, %rdi
1:  pause
    call clock_ticks
    cmp %rdi, %rax
    jb 1b
    mov ap_vector(%rip), %eax
    or $0x4600, %eax             // SIPI
    call ap_startup
    jc 7f
    call clock_ticks
    add %rax, %rbx               // one-second deadline for all arrivals
2:  mov ap_total(%rip), %eax
    cmp ap_target(%rip), %eax
    jae 7f
    shl $6, %eax
    cmpl $1, ap_slots+AP_ONLINE(%rax)
    jne 3f
    incl ap_total(%rip)
    jmp 2b
3:  pause
    call clock_ticks
    cmp %rbx, %rax
    jb 2b
7:  pop %rbx
8:  mov ap_total(%rip), %eax
9:  ret

.global smp_cpu_id
smp_cpu_id:
    push %rbx
    mov $1, %eax
    cpuid
    shr $24, %ebx
    movzbl ap_indices(%rbx), %eax
    pop %rbx
    ret

// XADD allocates FIFO tickets. Aligned loads and stores provide acquire
// and release on x86. PAUSE does not require interrupts or a wakeup IPI.
.global smp_ticket_take
smp_ticket_take:
    shl $7, %edi
    mov $1, %eax
    lock xaddq %rax, kernel_locks(%rdi)
1:  cmpq %rax, kernel_locks+8(%rdi)
    je 2f
    pause
    jmp 1b
2:  ret

.global smp_ticket_drop
smp_ticket_drop:
    shl $7, %edi
    inc %rsi
    mov %rsi, kernel_locks+8(%rdi)
    ret

.global smp_ticket_tail
smp_ticket_tail:
    shl $7, %edi
    mov kernel_locks(%rdi), %rax
    ret

.global smp_relax
smp_relax:
    pause
    ret

.pushsection .bss
.p2align 7
kernel_locks: .zero 2 * 128
ap_stack_low: .zero AP_MAX * 8
ap_stack_top: .zero AP_MAX * 8
.popsection

// Published before the AP_STATE store for the next job. The idle
// interrupt frame has already unwound when ap_idle changes RSP.
.global smp_install_stack
smp_install_stack:
    mov %rsi, ap_stack_low(,%rdi,8)
    mov %rdx, ap_stack_top(,%rdi,8)
    ret

.global smp_stack_remaining
smp_stack_remaining:
    test %rdi, %rdi
    jz 1f
    mov ap_stack_low(,%rdi,8), %rcx
    mov ap_stack_top(,%rdi,8), %rdx
    test %rdx, %rdx
    jnz 2f
    imul $AP_STACK, %rdi, %rdx
    add $ap_stacks, %rdx
    lea -AP_STACK(%rdx), %rcx
    jmp 2f
1:  mov $stack_bottom, %ecx
    mov $stack_top, %edx
2:  xor %eax, %eax
    cmp %rcx, %rsp
    jbe 3f
    cmp %rdx, %rsp
    ja 3f
    mov %rsp, %rax
    sub %rcx, %rax
3:  ret

// Giant serializes the idle mask. Send just one directed wake per park.
// IF stays clear from idle registration until STI's interrupt shadow.
.global smp_kick
smp_kick:
    test %edi, %edi
    jnz 1f
    movl $1, ap_slots+AP_NOTIFIED(%rip)
1:  shl $6, %edi
    mov ap_slots+AP_ID(%rdi), %edx
    mov $(0x4000 + AP_WAKE), %eax
    jmp ap_send

.global smp_prepare_idle
smp_prepare_idle:
    movl $0, ap_slots+AP_NOTIFIED(%rip)
    ret

.global smp_boot_notice
.set smp_boot_notice, ap_slots+AP_NOTIFIED

.global smp_park
smp_park:
    push %rbx
    mov %edi, %ebx
    call smp_idle_idt
    shl $6, %ebx
1:  sti
    hlt
    cli
    cmpl $1, ap_slots+AP_NOTIFIED(%rbx)
    jne 1b
    movl $0, ap_slots+AP_NOTIFIED(%rbx)
    pop %rbx
    ret

.global smp_submit
smp_submit:
    shl $6, %edi
    add $ap_slots, %edi
    mov %rsi, AP_WORK(%rdi)
    mov %rdx, AP_ARGS(%rdi)
    mov %rcx, AP_ARGS+8(%rdi)
    mov %r8, AP_ARGS+16(%rdi)
    mov %r9, AP_ARGS+24(%rdi)
    movl $1, AP_STATE(%rdi)      // release job before the IPI
    mov AP_ID(%rdi), %edx
    mov $(0x4000 + AP_WAKE), %eax
    jmp ap_send

.global smp_join
smp_join:
    shl $6, %edi
    add $ap_slots, %edi
1:  cmpl $2, AP_STATE(%rdi)
    je 2f
    pause
    jmp 1b
2:  mov AP_RESULT(%rdi), %rax    // state load acquired the completed job
    movl $0, AP_STATE(%rdi)
    ret

// Opt-in guest fixture: exercise the AP's full idle IDT, including its
// fail-stop path for an unexpected interrupt vector.
.global smp_idle_fault_test
smp_idle_fault_test:
    int $0x40
    ret

.section .rodata,"a",@progbits
.balign 8
ap_gdt:
    .quad 0, 0x00af9b000000ffff, 0x00cf93000000ffff, 0x00cf9b000000ffff
ap_mxcsr: .long 0x1f80

.data
.balign 4
ap_next: .long 1
.bss
.balign 64
ap_slots: .zero AP_MAX * AP_STRIDE
ap_indices: .zero 256
ap_root: .zero 8
ap_mmio: .zero 8
ap_target: .zero 4
ap_total: .zero 4
ap_vector: .zero 4
ap_directed: .zero 1
.balign 16
ap_stacks: .zero (AP_MAX - 1) * AP_STACK
