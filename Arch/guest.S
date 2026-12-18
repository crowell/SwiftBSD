.section .guest,"a",@progbits
.balign 16
.global guest_begin, guest_end
guest_begin:
#if defined(NATIVE_ROOT) && !defined(FULL_BASE)
.skip RESCUE_BYTES
#elif !defined(FULL_BASE) && !defined(WORLD_ONLY)
.incbin ".build/rescue"
#endif
guest_end:
.section .world,"a",@progbits
#ifdef DESKTOP_MANIFEST
.incbin DESKTOP_MANIFEST
#elif defined(NATIVE_ROOT) && defined(FULL_BASE)
.incbin ".build/native-login.bin"
#elif defined(NATIVE_ROOT)
.incbin ".build/native-world.bin"
#elif !defined(FULL_BASE)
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
