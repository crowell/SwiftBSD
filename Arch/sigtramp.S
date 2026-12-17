// Position-independent EL0 code copied into the user signal page.
.section .rodata.sigtramp,"a",%progbits
.balign 16
.global sigtramp_begin, sigtramp_end
sigtramp_begin:
    blr x8                  // handler(signo, siginfo, ucontext)
    add x0, sp, #80         // offsetof(struct sigframe, sf_uc)
    mov x8, #417            // FreeBSD sigreturn
    svc #0
    mov x0, #127            // Invalid frame. Never fall through the page.
    mov x8, #1              // _exit
    svc #0
    brk #0
sigtramp_end:
