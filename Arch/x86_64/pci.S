// PCI configuration mechanism #1. These boot-time helpers write the
// address latch (CF8) only. There is no write primitive for the data
// port (CFC), including for device sizing or enabling decode.
.text
.global x86_pci_selector, x86_pci_read, x86_pci_restore
x86_pci_selector:
    mov $0xcf8, %dx
    inl %dx, %eax
    ret

x86_pci_read:
    mov %edi, %eax
    and $0xff000003, %eax
    cmp $0x80000000, %eax       // segment zero, aligned conventional DWORD
    jne 1f
    mov $0xcf8, %dx
    mov %edi, %eax
    outl %eax, %dx
    inl %dx, %eax
    cmp %edi, %eax              // no usable address latch
    jne 1f
    mov $0xcfc, %dx
    inl %dx, %eax
    ret
1:  mov $-1, %eax
    ret

x86_pci_restore:
    mov $0xcf8, %dx
    mov %edi, %eax
    outl %eax, %dx
    ret
