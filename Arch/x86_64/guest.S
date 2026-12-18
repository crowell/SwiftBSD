.section .guest,"a",@progbits
#if defined(NATIVE_ROOT) && !defined(FULL_BASE)
.skip RESCUE_BYTES
#elif !defined(FULL_BASE) && !defined(WORLD_ONLY)
.incbin ".build/x86_64/rescue"
#endif
.section .world,"a",@progbits
#ifdef DESKTOP_MANIFEST
.incbin DESKTOP_MANIFEST
#elif defined(NATIVE_ROOT) && defined(FULL_BASE)
.incbin ".build/x86_64/native-login.bin"
#elif defined(NATIVE_ROOT)
.incbin ".build/x86_64/native-world.bin"
#elif !defined(FULL_BASE)
.incbin ".build/x86_64/world.bin"
#endif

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
