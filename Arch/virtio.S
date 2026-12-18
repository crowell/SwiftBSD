// Volatile device registers, and the single-copy producer/consumer index
// accesses for QEMU's coherent split rings. Descriptor and payload fields
// are ordinary RAM only while the guest owns them.
.text
.global virtio_acquire, virtio_release, virtio_fence, virtio_pause
.global virtio_read8, virtio_read32, virtio_write32
#ifdef __aarch64__
virtio_acquire:
    ldarh w0, [x0]
    ret
virtio_release:
    stlrh w1, [x0]
    ret
virtio_fence:
    dmb osh
    ret
virtio_pause:
    yield
    ret
virtio_read8:
    mov w0, w0
    ldrb w0, [x0]
    ret
virtio_read32:
    mov w0, w0
    ldr w0, [x0]
    ret
virtio_write32:
    mov w0, w0
    str w1, [x0]
    ret
#else
// UC register window programmed once by UserSpace.initialize.
.global storage_read32, storage_write32
storage_read32:
    movl (%rdi), %eax
    ret
storage_write32:
    movl %esi, (%rdi)
    ret
// TSO provides acquire and release for aligned loads and stores.
virtio_acquire:
    movzwl (%rdi), %eax
    ret
virtio_release:
    movw %si, (%rdi)
    ret
virtio_fence:
    mfence
    ret
virtio_pause:
    pause
    ret
.global virtio_read16, virtio_write16, virtio_write8
virtio_read8:
    mov %edi, %edx
    inb %dx, %al
    ret
virtio_read16:
    mov %edi, %edx
    inw %dx, %ax
    ret
virtio_read32:
    mov %edi, %edx
    inl %dx, %eax
    ret
virtio_write8:
    mov %edi, %edx
    mov %esi, %eax
    outb %al, %dx
    ret
virtio_write16:
    mov %edi, %edx
    mov %esi, %eax
    outw %ax, %dx
    ret
virtio_write32:
    mov %edi, %edx
    mov %esi, %eax
    outl %eax, %dx
    ret
#endif
