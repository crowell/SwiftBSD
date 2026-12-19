// Enter in long mode with the kernel arena identity-mapped.
.section .text.boot,"ax",@progbits
.global _start
_start:
    cli
    cld
    movq %rdi, boot_ram(%rip)   // Both loaders supply the firmware byte count.
    movq %rsi, boot_console(%rip)
    xor %ebp, %ebp
    mov $stack_top, %esp
    mov $bss_start, %edi
    mov $bss_end, %ecx
    sub %edi, %ecx
    xor %eax, %eax
    rep stosb
    fninit
    ldmxcsr mxcsr_default(%rip)

    // COM1: 115200 baud, 8N1, FIFO enabled, polling only.
    test %rsi, %rsi
    jz 1f                         // BIOS boot already verified COM1.
    testb $1, (%rsi)
    jz 2f
1:  movb $1, serial_present(%rip)
    mov $0x3f9, %dx
    outb %al, %dx
    mov $0x3fb, %dx
    mov $0x80, %al
    outb %al, %dx
    mov $0x3f8, %dx
    mov $1, %al
    outb %al, %dx
    inc %dx
    xor %eax, %eax
    outb %al, %dx
    mov $0x3fb, %dx
    mov $3, %al
    outb %al, %dx
    dec %dx
    mov $7, %al
    outb %al, %dx
    mov $0x3fc, %dx
    mov $3, %al
    outb %al, %dx
2:  // The final kernel page tables make this guard read-only.
    call cpu_random
    test %rax, %rax
    jz no_entropy
    mov %rax, __stack_chk_guard(%rip)
    mov boot_console(%rip), %rdi
    call x86_prepare_ap
    call kernel_main
    jmp power_off

no_entropy:
    lea entropy_error(%rip), %rsi
1:  lodsb
    test %al, %al
    jz power_off
    movzbl %al, %edi
    call uart_write
    jmp 1b

.data
.balign 8
boot_ram: .quad 0
boot_console: .quad 0
serial_present: .byte 0

.text
.global firmware_memory
firmware_memory:
    movq boot_ram(%rip), %rax
    ret

.global firmware_console
firmware_console:
    movq boot_console(%rip), %rax
    ret

// Poll a firmware-initialized i8042. Return -1 if no keyboard byte
// is available. Drain mouse data and bytes with timeout/parity errors.
.global x86_keyboard_poll
x86_keyboard_poll:
    inb $0x64, %al
    cmp $0xff, %al
    je 1f
    test $1, %al
    jz 1f
    test $0xe0, %al
    inb $0x60, %al
    jnz 1f
    movzbl %al, %eax
    ret
1:  mov $-1, %eax
    ret

.global uart_write, uart_read
uart_write:
    cmpb $0, serial_present(%rip)
    je 2f
    mov $0x3fd, %dx
1:  inb %dx, %al
    test $0x20, %al
    jz 1b
    mov $0x3f8, %dx
    mov %dil, %al
    outb %al, %dx
2:  ret
uart_read:
    mov $0x3fd, %dx
1:  inb %dx, %al
    test $1, %al
    jz 1b
    mov $0x3f8, %dx
    inb %dx, %al
    movzbl %al, %eax
    ret

.global enable_mmu, flush_tlb, sync_code
enable_mmu:
    mov %rdi, %cr3
    ret
.global flush_page
flush_page:
    invlpg (%rdi)
    invlpg (%rsi)
    ret
flush_tlb:
    mov %cr3, %rax
    mov %rax, %cr3
    ret
.global memory_fence
memory_fence:
    mfence
    ret
sync_code:
    push %rbx
    xor %eax, %eax
    cpuid
    pop %rbx
    ret

.global kernel_identity
kernel_identity:
    lea osreldate(%rip), %rax
    ret

.global kernel_image_size
kernel_image_size:
    mov $stack_top, %eax
    sub $_start, %eax
    ret

.global guest_address, guest_size, writable_start
guest_address:
    mov $guest_begin, %eax
    ret
guest_size:
    mov $guest_end, %eax
    sub $guest_begin, %eax
    ret
writable_start:
    mov $data_start, %eax
    ret

.global cpu_random
cpu_random:
    push %rbx
    mov $1, %eax
    cpuid
    pop %rbx
    test $0x40000000, %ecx      // RDRAND
    jz 2f
    mov $16, %ecx
1:  rdrand %rax
    jnc 4f
    test %rax, %rax
    jnz 3f
4:  pause
    loop 1b
2:  xor %eax, %eax              // Unsupported or hardware not ready
3:  ret

// Return the classic CPUID feature bits only for QEMU TCG. A hypervisor
// bit alone does not identify a machine or its emulated devices.
// Clobbers RAX, RCX, RDX and RSI.
.global x86_tcg_features
x86_tcg_features:
    push %rbx
    mov $1, %eax
    cpuid
    test %ecx, %ecx
    jns 1f
    mov %edx, %esi
    mov $0x40000000, %eax
    cpuid
    cmp $0x54474354, %ebx        // "TCGTCGTCGTCG"
    jne 1f
    cmp $0x43544743, %ecx
    jne 1f
    cmp $0x47435447, %edx
    jne 1f
    mov %esi, %eax
    pop %rbx
    ret
1:  xor %eax, %eax
    pop %rbx
    ret

.global power_off
power_off:
    cli
    call x86_tcg_features
    test %eax, %eax
    jz 1f
    // Only known PIIX4 / ICH9 controllers under QEMU TCG, using
    // the SeaBIOS or OVMF port assignments checked below.
    mov $0x80000b00, %edi        // 00:01.3
    call read_pm_config
    cmp $0x71138086, %eax
    jne 2f
    or $0x80, %edi               // PIIX4 PMREGMISC.IOSE
    call read_pm_config
    test $1, %al
    jz 1f
    sub $0x40, %edi
    call read_pm_config
    cmp $0xb001, %eax            // OVMF on i440fx with PIIX4
    jne 3f
    mov $0xb004, %dx
    jmp 4f
2:
    mov $0x8000f800, %edi        // 00:1f.0
    call read_pm_config
    cmp $0x29188086, %eax
    jne 1f
    or $0x44, %edi               // ICH9 ACPI_CNTL.ACPI_EN
    call read_pm_config
    test $0x80, %al
    jz 1f
    sub $4, %edi
    call read_pm_config
3:  cmp $0x601, %eax             // PMBASE at 0x40, bit 0 indicates I/O
    jne 1f
    mov $0x604, %dx              // ACPI PM1_CNT, S5
4:  mov $0x2000, %ax
    outw %ax, %dx
1:  hlt                         // Physical PC: halt
    jmp 1b

// Read a single PCI configuration dword, preserving the address latch.
read_pm_config:
    mov $0xcf8, %dx
    inl %dx, %eax
    mov %eax, %ecx
    mov %edi, %eax
    outl %eax, %dx
    mov $0xcfc, %dx
    inl %dx, %eax
    xchg %eax, %ecx
    mov $0xcf8, %dx
    outl %eax, %dx
    mov %ecx, %eax
    ret

// Freestanding compiler intrinsics, SysV ABI. Leave DF clear.
.global memcpy, memmove, memset, bzero
memmove:
    cmp %rsi, %rdi
    jbe memcpy
    mov %rdi, %rax
    sub %rsi, %rax
    cmp %rdx, %rax
    jae memcpy
    mov %rdi, %rax
    mov %rdx, %rcx
    lea -1(%rdi,%rcx), %rdi
    lea -1(%rsi,%rcx), %rsi
    std
    rep movsb
    cld
    ret
// SSE2 is enabled before entering the kernel. Use caller-saved XMM
// registers for full cache lines without reading past the requested end.
// memmove handles backward overlap separately above.
memcpy:
    mov %rdi, %rax
    cmp $64, %rdx
    jb 2f
1:  movdqu 0(%rsi), %xmm0
    movdqu 16(%rsi), %xmm1
    movdqu 32(%rsi), %xmm2
    movdqu 48(%rsi), %xmm3
    movdqu %xmm0, 0(%rdi)
    movdqu %xmm1, 16(%rdi)
    movdqu %xmm2, 32(%rdi)
    movdqu %xmm3, 48(%rdi)
    add $64, %rsi
    add $64, %rdi
    sub $64, %rdx
    cmp $64, %rdx
    jae 1b
2:  mov %rdx, %rcx
    shr $3, %rcx
    rep movsq
    and $7, %edx
    mov %edx, %ecx
    rep movsb
    ret
bzero:
    mov %rsi, %rdx
    xor %esi, %esi
memset:
    mov %rdi, %r8
    mov %rdx, %rcx
    movzbl %sil, %eax
    cmp $64, %rcx
    jb 2f
    imul $0x01010101, %eax, %eax
    movd %eax, %xmm0
    pshufd $0, %xmm0, %xmm0
1:  movdqu %xmm0, 0(%rdi)
    movdqu %xmm0, 16(%rdi)
    movdqu %xmm0, 32(%rdi)
    movdqu %xmm0, 48(%rdi)
    add $64, %rdi
    sub $64, %rcx
    cmp $64, %rcx
    jae 1b
2:  rep stosb
    mov %r8, %rax
    ret

.global __stack_chk_fail
__stack_chk_fail:
    mov $'!', %edi
    call uart_write
    jmp power_off
.section .rodata,"a",@progbits
#include "../identity.inc"
.balign 8
.global __stack_chk_guard
__stack_chk_guard:
    .quad 0
mxcsr_default:
    .long 0x1f80
entropy_error:
    .asciz "SwiftBSD: RDRAND failed after firmware handoff.\r\n"

.text
.global world_address, world_size
world_address:
    mov $world_begin, %eax
    ret
world_size:
    mov $world_end, %eax
    sub $world_begin, %eax
    ret

.text
.global uart_ready
uart_ready:
    xor %eax, %eax
    cmpb $0, serial_present(%rip)
    je 1f
    mov $0x3fd, %dx
    inb %dx, %al
    and $1, %eax
1:  ret
