.section .guest,"a",@progbits
.incbin ".build/x86_64/rescue"
.section .world,"a",@progbits
.incbin ".build/x86_64/world.bin"

.text
.global trampoline_address, trampoline_length
trampoline_address:
    leaq sigtramp_begin(%rip), %rax
    ret
trampoline_length:
    leaq sigtramp_end(%rip), %rax
    leaq sigtramp_begin(%rip), %rdx
    subq %rdx, %rax
    ret
