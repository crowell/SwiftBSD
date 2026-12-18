.section .guest,"a",@progbits
.balign 16
.global guest_begin, guest_end
guest_begin:
#if !defined(FULL_BASE) && !defined(WORLD_ONLY)
.incbin ".build/rescue"
#endif
guest_end:
.section .world,"a",@progbits
#ifndef FULL_BASE
.incbin ".build/world.bin"
#endif

.text
.global trampoline_address, trampoline_length
trampoline_address:
    ldr x0, =sigtramp_begin
    ret
trampoline_length:
    ldr x0, =sigtramp_end
    ldr x1, =sigtramp_begin
    sub x0, x0, x1
    ret
