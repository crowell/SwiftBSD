#include "../x86_64/preflight.inc"
.text
.global com1_present, entropy_available
com1_present:
    probe_com1
    ret
entropy_available:
    pushq %rbx
    probe_rdrand
    popq %rbx
    ret

.global cpu_supported
cpu_supported:
    movq %cr4, %rax
    testl $0x1000, %eax         // temporary map needs four-level paging
    jnz 1f
    pushq %rbx
    movl $0x80000001, %eax
    cpuid
    popq %rbx
    shrl $20, %edx              // NX
    andl $1, %edx
    movl %edx, %eax
    ret
1:  xorl %eax, %eax
    ret

// The EFI image may be above the kernel. Keep the transition in a single
// page and use no stack once the temporary identity map is active.
.p2align 7
.global enter_kernel
enter_kernel:
    cli
    cld
    movq %r8, %rdi             // Firmware RAM byte count for _start.
    movq %r9, %rsi             // BootConsole in reserved low RAM.
    movq %rcx, %r8
    movq %rdx, %r9
    movl $0xc0000080, %ecx
    rdmsr
    orl $0x800, %eax            // EFER.NXE
    wrmsr
    movq %cr0, %rax
    andq $-13, %rax             // clear EM and TS
    orq $0x10002, %rax          // WP and MP
    movq %rax, %cr0
    movq %cr4, %rax
    andq $~0x50080, %rax        // clear FSGSBASE, OSXSAVE and global pages
    orq $0x620, %rax            // PAE, OSFXSR, OSXMMEXCPT
    movq %rax, %cr4
    movq %r8, %cr3
    jmp *%r9

.section .rdata,"dr"
.balign 8
.global kernel
kernel:
    .quad payload, payload_end - payload
.balign 16
payload:
    .incbin PAYLOAD
payload_end:
