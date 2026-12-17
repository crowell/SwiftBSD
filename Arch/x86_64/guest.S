.section .guest,"a",@progbits
.incbin ".build/x86_64/rescue"
.section .world,"a",@progbits
.incbin ".build/x86_64/world.bin"
