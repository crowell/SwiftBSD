// Raw BIOS disk. Sector 0 loads sectors 1..7 immediately after itself.
// The remainder contains a flat kernel padded to 32 KiB transfer units.
#if KERNEL_CHUNKS < 1 || KERNEL_CHUNKS > 2048
#error kernel exceeds the reserved 64 MiB physical image area
#endif
#include "preflight.inc"
.section .text
.code16
.global _start
_start:
    ljmp $0, $canonical
canonical:
    cli
    xorw %ax, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    movw $0x7c00, %sp
    cld
    sti
    movb %dl, drive
    probe_com1
    movb %al, serial_present
    testb %al, %al
    movw $bad_serial, %si
    jz fatal
    movb drive, %dl
    movw $0x55aa, %bx
    movb $0x41, %ah
    stc
    int $0x13
    jc disk_error
    cmpw $0xaa55, %bx
    jne disk_error
    testb $1, %cl
    jz disk_error
    movw $loader_read, %si
    call disk_read
    jmp stage2

disk_read:
    movb drive, %dl
    movb $0x42, %ah
    stc
    int $0x13
    jc disk_error
    ret

disk_error:
    movw $bad_disk, %si
fatal:
    // BIOS teletype for physical PCs and COM1 for headless QEMU.
    cmpb $0, serial_present
    je print_error
    movw $0x3fb, %dx
    movb $0x80, %al
    outb %al, %dx
    movw $0x3f8, %dx
    movb $1, %al
    outb %al, %dx
    incw %dx
    xorb %al, %al
    outb %al, %dx
    movw $0x3fb, %dx
    movb $3, %al
    outb %al, %dx
print_error:
    cld
    lodsb
    testb %al, %al
    jz halt
    cmpb $0, serial_present
    je display_only
    movb %al, %ah
    movw $0x3fd, %dx
    movw $0xffff, %cx
1:  inb %dx, %al
    testb $0x20, %al
    loopz 1b
    movw $0x3f8, %dx
    movb %ah, %al
    outb %al, %dx
display_only:
    movw $7, %bx
    movb $0x0e, %ah
    int $0x10
    jmp print_error
halt:
    cli
    hlt
    jmp halt

drive: .byte 0
serial_present: .byte 0
bad_serial: .asciz "SwiftBSD: enable a 16550-compatible COM1 at 0x3f8 (115200 8N1)"
bad_disk: .asciz "SwiftBSD: BIOS disk read failed"
.balign 4
loader_read:
    .byte 16, 0
    .word 7, 0x7e00, 0
    .quad 1

// One active non-filesystem partition for BIOSes requiring a partition table.
.org 446
    .byte 0x80, 0, 2, 0, 0xda, 0xfe, 0xff, 0xff
    .long 1, 7 + KERNEL_CHUNKS * 64
.org 510
    .word 0xaa55

stage2:
    movl $0x80000000, %eax
    cpuid
    cmpl $0x80000001, %eax
    jb cpu_error
    movl $0x80000001, %eax
    cpuid
    andl $0x20100000, %edx       // Long mode + NX
    cmpl $0x20100000, %edx
    jne cpu_error
    probe_rdrand
    testl %eax, %eax
    movw $bad_random, %si
    jz fatal

    // Require a contiguous usable E820 record for each fixed physical arena.
    // Package guests can use up to three GiB beyond the PCI hole.
    xorl %ebx, %ebx
memory_map:
    movw $0x5000, %di
    movl $0xe820, %eax
    movl $0x534d4150, %edx       // SMAP
    movl $24, %ecx
    movl $1, 20(%di)
    int $0x15
    jc memory_done               // Some firmware ends the list with CF set.
    cmpl $0x534d4150, %eax
    jne memory_error
    cmpl $20, %ecx
    jb memory_error
    cmpl $24, %ecx
    jb 1f
    testb $1, 20(%di)
    jz next_entry
1:
    cmpl $1, 16(%di)
    jne next_entry
    // Accumulate enabled E820 RAM, including memory outside the managed
    // arenas. A PCI hole is not RAM. Reject wrapped addresses and totals.
    movl (%di), %eax
    movl 4(%di), %edx
    addl 8(%di), %eax
    adcl 12(%di), %edx
    jc memory_error
    movl 8(%di), %ecx
    addl %ecx, ram_bytes
    movl 12(%di), %ecx
    adcl %ecx, ram_bytes+4
    jc memory_error
#if XFCE && PACKAGES
    // Records may arrive in either order.
    cmpl $1, 4(%di)
    ja next_entry
    jb check_high_end
    cmpl $0, (%di)
    jne next_entry
check_high_end:
    cmpl $1, %edx
    jb check_low
    ja all_banks
    cmpl $0x40000000, %eax
    jb check_low
    cmpl $0x80000000, %eax
    jb high_covered
    cmpl $0xc0000000, %eax
    jae all_banks
    movb $2, upper_banks
    jmp high_covered
all_banks:
    movb $3, upper_banks
high_covered:
    orb $2, arena_mask
check_low:
    cmpl $0, 4(%di)
    jne next_entry
    cmpl $0x10000000, (%di)
    ja next_entry
    testl %edx, %edx
    jnz low_covered
    cmpl $0xbf000000, %eax
    jb next_entry
low_covered:
    orb $1, arena_mask
#else
    cmpl $0, 4(%di)
    jne next_entry
    cmpl $0x10000000, (%di)
    ja next_entry
    testl %edx, %edx
    jnz low_covered
#if XFCE
    cmpl $0x40000000, %eax
#else
    cmpl $0x28000000, %eax
#endif
    jb next_entry
low_covered:
    orb $1, arena_mask
#endif
next_entry:
    testl %ebx, %ebx
    jnz memory_map
memory_done:
#if XFCE && PACKAGES
    cmpb $3, arena_mask
#else
    cmpb $1, arena_mask
#endif
    je memory_ready
memory_error:
    movw $bad_memory, %si
    jmp fatal
cpu_error:
    movw $bad_cpu, %si
    jmp fatal

memory_ready:
    call check_a20
    jne read_chunk
    movw $0x2401, %ax            // BIOS A20 support
    int $0x15
    call check_a20
    jne read_chunk
    inb $0x92, %al               // Fast A20, keep reset deasserted
    andb $0xfe, %al
    orb $2, %al
    outb %al, $0x92
    call check_a20
    jne read_chunk
    movw $bad_a20, %si
    jmp fatal

// ZF is set if the E820 scratch address aliases the byte 1 MiB above it.
// Only modify the low address, and restore it before enabling interrupts.
check_a20:
    cli
    pushw %es
    movw $0xffff, %ax
    movw %ax, %es
    movb 0x5000, %ah
    movb %es:0x5010, %al
    notb %al
    movb %al, 0x5000
    cmpb %es:0x5010, %al
    movb %ah, 0x5000
    popw %es
    sti
    ret

read_chunk:
    // Use a low bounce buffer. Traditional BIOS EDD cannot reliably
    // transfer directly into extended memory or across a 64 KiB boundary.
    movw $64, kernel_read + 2
    movw $kernel_read, %si
    call disk_read
    cli
    lgdt gdt_pointer
    movl %cr0, %eax
    orl $1, %eax
    movl %eax, %cr0
    ljmpl $0x28, $copy_chunk

.code32
copy_chunk:
    movw $0x10, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    cld
    movl $0x10000, %esi
    movl destination, %edi
    movl $8192, %ecx
    rep movsl
    movl %edi, destination
    addl $64, kernel_read + 8
    decl remaining
    jz setup_paging
    ljmp $0x30, $leave_protected

.code16
leave_protected:
    movw $0x38, %ax
    movw %ax, %ds
    movw %ax, %es
    movw %ax, %ss
    movl %cr0, %eax
    andl $-2, %eax
    movl %eax, %cr0
    ljmp $0, $real_mode
real_mode:
    xorw %ax, %ax
    movw %ax, %ss
    movw %ax, %ds
    movw %ax, %es
    sti
    jmp read_chunk

.code32
setup_paging:
#if XFCE && PACKAGES
    // Pass the verified bank count in the retired E820 scratch buffer.
    movzbl upper_banks, %eax
    movl %eax, 0x5000
    movl $0, 0x5004
#endif
    // Temporary identity map, 320 supervisor-only 2 MiB pages. Swift
    // replaces it with per-region permissions before entering ring 3.
    xorl %eax, %eax
    movl $0x1000, %edi
    movl $3072, %ecx
    rep stosl
    movl $0x2003, 0x1000
    movl $0x3003, 0x2000
    movl $0x3000, %edi
    movl $0x83, %eax
    movl $320, %ecx
1:  movl %eax, (%edi)
    addl $0x200000, %eax
    addl $8, %edi
    loop 1b
    movl %cr4, %eax
    orl $0x620, %eax             // PAE, OSFXSR, OSXMMEXCPT
    movl %eax, %cr4
    movl $0x1000, %eax
    movl %eax, %cr3
    movl $0xc0000080, %ecx
    rdmsr
    orl $0x900, %eax             // EFER.LME | EFER.NXE
    wrmsr
    movl %cr0, %eax
    andl $-13, %eax              // Clear EM, TS
    orl $0x80010002, %eax        // Paging, supervisor WP, MP
    movl %eax, %cr0
    ljmp $0x08, $long_mode

.code64
long_mode:
    movq ram_bytes(%rip), %rdi
    xorl %esi, %esi              // BIOS requires COM1, no GOP handoff.
    movl $0x10000000, %eax
    jmp *%rax

.balign 8
gdt:
    .quad 0, 0x00af9a000000ffff, 0x00cf92000000ffff // Ring 0 code/data
    .quad 0x00cff2000000ffff, 0x00affa000000ffff    // Ring 3 data/code
    .quad 0x00cf9a000000ffff                        // 32-bit code
    .quad 0x00009a000000ffff, 0x000092000000ffff    // 16-bit code/data
gdt_pointer:
    .word gdt_pointer - gdt - 1
    .long gdt
.balign 4
kernel_read:
    .byte 16, 0
    .word 64, 0, 0x1000
    .quad 8
destination: .long 0x10000000
remaining: .long KERNEL_CHUNKS
ram_bytes: .quad 0
arena_mask: .byte 0
#if XFCE && PACKAGES
upper_banks: .byte 1
bad_memory: .asciz "SwiftBSD: need usable RAM at 256-3056 MiB and 4096-5120 MiB"
#elif XFCE
bad_memory: .asciz "SwiftBSD: need usable RAM at 256-1024 MiB"
#else
bad_memory: .asciz "SwiftBSD: need usable RAM from 256 through 640 MiB"
#endif
bad_random: .asciz "SwiftBSD: enable CPU RDRAND support for FreeBSD user programs"
bad_cpu: .asciz "SwiftBSD: need x86-64 with NX"
bad_a20: .asciz "SwiftBSD: cannot enable A20"
.org 4096
