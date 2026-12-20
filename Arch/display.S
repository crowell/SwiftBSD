// The QEMU frame and DMA pages stay supervisor-only, NX and identity mapped.
// Xorg owns one 1024 x 768 x 4 scanout. The built-in desktop also needs
// work and wallpaper surfaces. DMA uses a page for fw_cfg and two 8 KiB rings.
.bss
.balign 4096
frame:
    .skip 3145728
#ifdef COMPOSITOR
    .skip 2 * 3145728
#endif
dma:
    .skip 20480
#ifdef __aarch64__
    // Optional VirtIO GPU control queue and its used ring.
    .skip 8192
#endif

.text
.global display_frame, display_dma, display_select, display_next
.global display_submit, display_status
#ifdef __aarch64__
display_frame:
    ldr x0, =frame
    ret
display_dma:
    ldr x0, =dma
    ret
display_select:
    mov x1, #0x09020000
    rev16 w0, w0
    strh w0, [x1, #8]
    ret
display_next:
    mov x0, #0x09020000
    ldrb w0, [x0]
    ret
display_submit:
    dsb sy
    mov x0, #0x09020000
    ldr x1, =dma
    rev x1, x1
    str x1, [x0, #16]
    dsb sy
    ret
display_status:
    ldr x0, =dma
    ldar w0, [x0]
    ret
#else
display_frame:
    mov $frame, %eax
    ret
display_dma:
    mov $dma, %eax
    ret
display_select:
    mov %edi, %eax
    mov $0x510, %dx
    outw %ax, %dx
    ret
display_next:
    mov $0x511, %dx
    inb %dx, %al
    ret
display_submit:
    mfence
    xor %eax, %eax
    mov $0x514, %dx
    outl %eax, %dx
    mov $dma, %eax
    bswap %eax
    mov $0x518, %dx
    outl %eax, %dx
    ret
display_status:
    mov dma(%rip), %eax
    ret

.global display_key, display_pointer_enable, display_pointer
// SeaBIOS sets up translated scan set 1. Drain AUX notifications without
// interpreting them as keystrokes. Zero means the controller is empty.
display_key:
    xor %eax, %eax
    inb $0x64, %al
    test $1, %al
    jz 1f
    test $0x20, %al
    inb $0x60, %al
    jnz 1f
    or $0x100, %eax
    ret
1:  xor %eax, %eax
    ret

// QEMU's emulated VMware absolute pointer. The host sends four 32-bit
// words per event. Pack flags, X and Y into the low 48 bits of the result.
.macro vmport cmd, arg
    mov $0x564d5868, %eax
    mov $\arg, %ebx
    mov $\cmd, %ecx
    mov $0x5658, %edx
    inl %dx, %eax
.endm
display_pointer_enable:
    push %rbx
    vmport 41, 0x45414552
    vmport 40, 0
    cmp $1, %ax
    jne 1f
    vmport 39, 1
    cmp $0x3442554a, %eax
    jne 1f
    vmport 41, 0x53424152
    mov $1, %eax
    pop %rbx
    ret
1:  xor %eax, %eax
    pop %rbx
    ret
display_pointer:
    push %rbx
    vmport 40, 0
    cmp $4, %ax
    jb 1f
    vmport 39, 4
    movzwl %ax, %eax
    movzwl %bx, %ebx
    movzwl %cx, %ecx
    shl $16, %rbx
    shl $32, %rcx
    or %rbx, %rax
    or %rcx, %rax
    bts $48, %rax
    pop %rbx
    ret
1:  xor %eax, %eax
    pop %rbx
    ret
#endif
