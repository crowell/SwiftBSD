// Boot CPU, interrupts masked. Prefer the CPUID crystal ratio when available.
// Otherwise calibrate TSC once with a PIT channel 2 one-shot (~50 ms).
.text
.global clock_ticks, clock_frequency, clock_rtc
clock_ticks:
    lfence
    rdtsc
    lfence
    shl $32, %rdx
    or %rdx, %rax
    ret
clock_frequency:
    push %rbx
    xor %eax, %eax
    cpuid
    cmp $0x15, %eax
    jb pit
    mov $0x15, %eax
    xor %ecx, %ecx
    cpuid
    test %eax, %eax
    jz pit
    test %ebx, %ebx
    jz pit
    test %ecx, %ecx
    jz pit
    mov %eax, %esi
    mov %ebx, %eax
    mulq %rcx
    divq %rsi
    jmp save_frequency
pit:
    inb $0x61, %al
    mov %al, %bl
    and $0xfc, %al
    outb %al, $0x61             // speaker off, gate low
    mov $0xb0, %al
    outb %al, $0x43
    mov $59659, %ax
    outb %al, $0x42
    mov %ah, %al
    outb %al, $0x42
    call clock_ticks
    mov %rax, %r8
    mov %bl, %al
    and $0xfc, %al
    or $1, %al
    outb %al, $0x61
    mov $2000000, %ecx
1:  inb $0x61, %al
    test $0x20, %al
    jnz 2f
    pause
    loop 1b
    xor %r8d, %r8d
    jmp 3f
2:  call clock_ticks
    sub %r8, %rax
    mov $1193182, %ecx
    mulq %rcx
    mov $59659, %ecx
    divq %rcx
    mov %rax, %r8
3:  mov %bl, %al
    outb %al, $0x61
    mov %r8, %rax
save_frequency:
    mov %rax, tsc_hz(%rip)
    pop %rbx
    ret

// Return a packed snapshot of the CMOS register bytes. An update in
// progress invalidates the sample. Swift requires two identical reads.
.macro sample reg
    movb $\reg, %al
    outb %al, $0x70
    inb $0x71, %al
    shl $8, %r8
    mov %al, %r8b
.endm
clock_rtc:
    mov $0x0a, %al
    outb %al, $0x70
    inb $0x71, %al
    test $0x80, %al
    jnz 1f
    xor %r8d, %r8d
    sample 0x0b     // status B
    sample 0x32     // century on PC-compatible QEMU
    sample 9        // year
    sample 8        // month
    sample 7        // day
    sample 4        // hour
    sample 2        // minute
    sample 0        // second
    mov $0x0a, %al
    outb %al, $0x70
    inb $0x71, %al
    test $0x80, %al
    jnz 1f
    mov %r8, %rax
    ret
1:  xor %eax, %eax
    ret

// QEMU TCG. SeaBIOS uses xAPIC MMIO. OVMF may enable x2APIC,
// whose register numbers are 0x800 + (MMIO offset / 16).
.macro lapic_read reg
    test %r15, %r15
    jz 8f
    movl \reg(%r15), %eax
    jmp 9f
8:  movl $(0x800 + (\reg >> 4)), %ecx
    rdmsr
9:
.endm
.macro lapic_write reg
    test %r15, %r15
    jz 8f
    movl %eax, \reg(%r15)
    jmp 9f
8:  movl $(0x800 + (\reg >> 4)), %ecx
    xorl %edx, %edx
    wrmsr
9:
.endm

// A 256-entry temporary IDT followed by saved state, private to this wait.
.set OLD_IDTR, 4096
.set WAIT_IDTR, 4106
.set OLD_SVR, 4116
.set OLD_TIMER, 4120
.set OLD_PIC1, 4124
.set OLD_PIC2, 4125
.set OLD_LINT0, 4128
.set OLD_LINT1, 4132
.set OLD_TPR, 4136
.set OLD_DIVIDER, 4140
.set OLD_COUNT, 4144
.set CALIBRATE, 4148
.set WAIT_FRAME, 4160

// The timer probe and calibration are shared. If the kernel opts in and
// this succeeds, permanently isolate the LAPIC timer from other interrupts
// on the boot CPU. The timer stays stopped until ring 3 entry.
.global enable_preemption
enable_preemption:
    mov $1, %eax
    cmpl $0, x86_quantum_ticks(%rip)
    jne 1f
    mov $1, %esi
    jmp timer_setup
1:  ret

.global clock_wait
clock_wait:
    xor %esi, %esi
timer_setup:
    push %rbx
    push %r12
    push %r13
    push %r14
    push %r15
    sub $WAIT_FRAME, %rsp
    mov %esi, CALIBRATE(%rsp)
    mov %rdi, %r12               // absolute TSC deadline
    xor %r11d, %r11d
    pushfq
    pop %rax
    test $0x200, %eax            // only enter with IF clear
    jnz wait_return
    sidt OLD_IDTR(%rsp)
    cmpw $511, OLD_IDTR(%rsp)        // initialized 32-vector exception table
    jne wait_done
    call x86_tcg_features
    and $0x10200, %eax           // APIC and PAT
    cmp $0x10200, %eax
    jne wait_done
    mov $0x1b, %ecx
    rdmsr
    test $0x800, %eax
    jz wait_done
    xor %r15d, %r15d
    test $0x400, %eax
    jnz check_apic
    test %edx, %edx
    jnz wait_done
    and $0xfffff000, %eax
    cmp $0xfee00000, %eax
    jne wait_done
    mov %eax, %r15d
    mov $0x277, %ecx             // PCD + PWT selects PAT entry 3
    rdmsr
    shr $24, %eax
    jnz wait_done                // must be UC

check_apic:
    lapic_read 0xf0              // software enabled
    test $0x100, %eax
    jz wait_done
    mov %eax, OLD_SVR(%rsp)
    lapic_read 0x320             // only borrow a masked timer
    test $0x10000, %eax
    jz wait_done
    test $0x40000, %eax          // no outstanding TSC-deadline timer
    jnz wait_done
    mov %eax, OLD_TIMER(%rsp)
    lapic_read 0xa0              // highest active priority must be below 15
    cmp $0xf0, %eax
    jae wait_done
    lapic_read 0x270             // no unrelated class-15 IRQ pending
    cmpl $0, x86_quantum_ticks(%rip)
    je 1f
    // A timer can expire just as SYSCALL masks IF. Its pending vector
    // is safe to consume in the wait loop, which rechecks the deadline.
    btr $30, %eax
    btr $29, %eax                // directed scheduler wakeup IPI
1:  test $0xffff0000, %eax
    jnz wait_done
    .irp offset,0x330,0x340,0x370
        lapic_read \offset       // thermal, performance, error LVT masked
        test $0x10000, %eax
        jz wait_done
    .endr

    // Keep exceptions intact. Build private ring-0 interrupt gates for
    // the wait only, including a safe return for a spurious interrupt.
    mov OLD_IDTR+2(%rsp), %rsi
    mov %rsp, %rdi
    mov $64, %ecx
    rep movsq
    lea wakeup(%rip), %rax       // linked below 4 GiB
    movabs $0x00008e0000080000, %rdx
    mov %ax, %dx
    shr $16, %rax
    shl $48, %rax
    or %rdx, %rax
    mov $224, %ecx
1:  stosq
    movq $0, (%rdi)
    add $8, %rdi
    loop 1b
    movw $4095, WAIT_IDTR(%rsp)
    movq %rsp, WAIT_IDTR+2(%rsp)
    lidt WAIT_IDTR(%rsp)

    // Block both PICs and LINT inputs. TPR blocks all priorities except
    // class 15. Use vector 254 for the timer and 255 for spurious IRQs.
    inb $0x21, %al
    mov %al, OLD_PIC1(%rsp)
    inb $0xa1, %al
    mov %al, OLD_PIC2(%rsp)
    mov $255, %al
    outb %al, $0x21
    outb %al, $0xa1
    lapic_read 0x350
    mov %eax, OLD_LINT0(%rsp)
    or $0x10000, %eax
    lapic_write 0x350
    lapic_read 0x360
    mov %eax, OLD_LINT1(%rsp)
    or $0x10000, %eax
    lapic_write 0x360
    lapic_read 0x80
    mov %eax, OLD_TPR(%rsp)
    mov $0xe0, %eax
    lapic_write 0x80
    mov OLD_SVR(%rsp), %eax
    or $255, %eax
    lapic_write 0xf0
    lapic_read 0x3e0
    mov %eax, OLD_DIVIDER(%rsp)
    lapic_read 0x380
    mov %eax, OLD_COUNT(%rsp)

    // Calibration at boot already measured the LAPIC/TSC ratio.
    // Reuse it instead of measuring another 500k TSC ticks per sleep.
    mov x86_quantum_ticks(%rip), %r14d
    test %r14d, %r14d
    jz 6f
    mov quantum_tsc(%rip), %r13
    jmp calibrated
6:  mov $500000, %r9d
    cmpl $0, CALIBRATE(%rsp)
    je 1f
    call clock_frequency
    xor %edx, %edx
    mov $100, %ecx
    div %rcx
    test %rax, %rax
    jz restore
    mov %rax, %r12               // TSC ticks in a 10 ms quantum
    mov $5000000, %r9d           // longer one-time sample reduces MMIO jitter

    // Measure timer ticks per TSC tick with delivery masked. Recheck the
    // deadline on each wake to tolerate rounding and split long periods.
1:  mov $0x100fe, %eax
    lapic_write 0x320
    mov $3, %eax                 // divide by 16
    lapic_write 0x3e0
    mov $-1, %eax
    lapic_write 0x380
    call clock_ticks
    mov %rax, %r8
    mov $100000, %ecx
2:  pause
    call clock_ticks
    sub %r8, %rax
    cmp %r9, %rax
    jae 3f
    loop 2b
    jmp restore
3:  mov %rax, %r13
    lapic_read 0x390
    not %eax
    test %eax, %eax
    jz restore
    mov %eax, %r14d
    cmp %r13, %r14
    jae restore
    xor %eax, %eax
    lapic_write 0x380
    cmpl $0, CALIBRATE(%rsp)
    jne save_quantum
calibrated:
    mov $0xfe, %eax
    lapic_write 0x320
arm_timer:
    cmpl $0, smp_boot_notice(%rip)
    jne elapsed
    call clock_ticks
    mov %r12, %r8
    sub %rax, %r8
    jbe elapsed
    mov %r8, %rax
    mul %r14
    div %r13
    mov $-1, %ecx
    cmp %rcx, %rax
    cmova %rcx, %rax
    test %eax, %eax
    jnz 4f
    inc %eax
4:  lapic_write 0x380
    xor %r11d, %r11d
    sti
    hlt
    cli
    test %r11d, %r11d
    jnz arm_timer
    jmp restore

wakeup:
    andq $-513, 16(%rsp)         // return with IF clear
    lapic_read 0x170
    test $0x60000000, %eax       // EOI the timer or the scheduler IPI
    jz 5f
    xor %eax, %eax
    lapic_write 0xb0
    mov $1, %r11d
5:  iretq

elapsed:
    mov $1, %r11d
restore:
    xor %eax, %eax
    lapic_write 0x380
    mov OLD_TIMER(%rsp), %eax
    lapic_write 0x320
    mov OLD_DIVIDER(%rsp), %eax
    lapic_write 0x3e0
    mov OLD_COUNT(%rsp), %eax
    lapic_write 0x380
    mov OLD_SVR(%rsp), %eax
    lapic_write 0xf0
    mov OLD_TPR(%rsp), %eax
    lapic_write 0x80
    mov OLD_LINT1(%rsp), %eax
    lapic_write 0x360
    mov OLD_LINT0(%rsp), %eax
    lapic_write 0x350
    mov OLD_PIC2(%rsp), %al
    outb %al, $0xa1
    mov OLD_PIC1(%rsp), %al
    outb %al, $0x21
    lidt OLD_IDTR(%rsp)
wait_done:
    // A cooperative CPU may have no usable LAPIC. With IF still clear
    // and all hardware state restored, poll only a short real deadline.
    // Never substitute this for successful timer preemption setup.
    test %r11d, %r11d
    jnz wait_return
    cmpl $0, CALIBRATE(%rsp)
    jne wait_return
    call clock_ticks
    mov %r12, %rcx
    sub %rax, %rcx
    jbe poll_elapsed
    cmp tsc_hz(%rip), %rcx       // at most one calibrated second
    ja wait_return
    mov $100000000, %ecx         // independent bound for a slow counter
1:  mov $256, %r9d               // emulators can repeat a sample
    mov %rax, %r8
2:  dec %ecx
    jz wait_return
    pause
    call clock_ticks
    cmp %r8, %rax
    jb wait_return               // regressing TSC
    ja 3f
    dec %r9d
    jnz 2b
    jmp wait_return              // stalled TSC
3:
    cmp %r12, %rax
    jb 1b
poll_elapsed:
    mov $1, %r11d
wait_return:
    mov %r11d, %eax
    add $WAIT_FRAME, %rsp
    pop %r15
    pop %r14
    pop %r13
    pop %r12
    pop %rbx
    ret

save_quantum:
    mov %r12, %rax
    mul %r14
    div %r13                     // measured LAPIC ticks in 10 ms
    cmp $1, %rax
    jb restore
    mov $-1, %ecx
    cmp %rcx, %rax
    ja restore
    mov %r12, quantum_tsc(%rip)
    mov %r15, quantum_apic(%rip)
    mov %eax, x86_quantum_ticks(%rip)
    lidt OLD_IDTR(%rsp)
    mov $1, %r11d
    jmp wait_done

// The BSP measured the local timer frequency once. Workers run on the
// same QEMU APIC bus, with their own timer and the same divide-by-16.
// Never touch the shared PIC, PIT, or the BSP's calibration state here.
.global x86_worker_timer
x86_worker_timer:
    push %r15
    xor %eax, %eax
    cmpl $0, x86_quantum_ticks(%rip)
    je 1f
    mov quantum_apic(%rip), %r15
    mov $0x100fe, %eax
    lapic_write 0x320
    xor %eax, %eax
    lapic_write 0x380
    mov $3, %eax
    lapic_write 0x3e0
    mov $1, %eax
1:  pop %r15
    ret

// Internal switch.S helpers, called only after successful calibration with
// IF clear and R15 saved. Clobber RAX, RCX, RDX and R15.
.global x86_arm_quantum, x86_stop_quantum
x86_arm_quantum:
    mov quantum_apic(%rip), %r15
    mov $0xfe, %eax
    lapic_write 0x320
    mov x86_quantum_ticks(%rip), %eax
    lapic_write 0x380
    ret
x86_stop_quantum:
    mov quantum_apic(%rip), %r15
    mov $0x100fe, %eax
    lapic_write 0x320
    xor %eax, %eax
    lapic_write 0x380
    lapic_read 0x170
    test $0x40000000, %eax       // EOI only the in-service timer
    jz 1f
    xor %eax, %eax
    lapic_write 0xb0
1:  ret

.bss
.balign 8
tsc_hz: .zero 8
quantum_apic: .zero 8
quantum_tsc: .zero 8
.global x86_quantum_ticks
x86_quantum_ticks: .zero 4
