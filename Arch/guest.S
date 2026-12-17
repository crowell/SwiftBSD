.section .guest,"a",@progbits
.balign 16
.global guest_begin, guest_end
guest_begin:
.incbin ".build/rescue"
guest_end:
.section .world,"a",@progbits
.incbin ".build/world.bin"
