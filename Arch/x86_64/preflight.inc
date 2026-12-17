// Shared between 16-bit BIOS and x64 UEFI. These probes avoid depending
// on firmware device tables. Register EAX is zero on failure.

// Reject an unconnected port before writing. Check that the 16450/16550
// scratch register holds two opposite values, then restore its original
// contents. Do not reconfigure a UART that firmware may still be using.
.macro probe_com1
    movw $0x3fd, %dx
    inb %dx, %al
    cmpb $0xff, %al
    je 2f
    movw $0x3ff, %dx
    inb %dx, %al
    movb %al, %ah
    movb $0x55, %al
    outb %al, %dx
    inb %dx, %al
    cmpb $0x55, %al
    jne 1f
    movb $0xaa, %al
    outb %al, %dx
    inb %dx, %al
    cmpb $0xaa, %al
1:  movb %ah, %al
    outb %al, %dx
    sete %al
    movzbl %al, %eax
    jmp 3f
2:  xorl %eax, %eax
3:
.endm

// Check both CPUID and an actual sample. cpu_random() reserves zero to
// signal unavailable entropy, including after the hardware retry limit.
.macro probe_rdrand
    movl $1, %eax
    cpuid
    testl $0x40000000, %ecx
    jz 2f
    movl $16, %ecx
1:  rdrand %eax
    jnc 3f
    testl %eax, %eax
    jnz 4f
3:  pause
    decl %ecx
    jnz 1b
2:  xorl %eax, %eax
4:
.endm
