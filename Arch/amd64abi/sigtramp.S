// Position-independent ring 3 code copied to the user signal page.
.section .rodata.sigtramp,"a",@progbits
.balign 16
.global sigtramp_begin, sigtramp_end
sigtramp_begin:
    callq *(%rsp)           // sf_ahu(signo, siginfo, ucontext)
    leaq 16(%rsp), %rdi     // offsetof(struct sigframe, sf_uc)
    pushq $0                // synthetic syscall return address
    movl $417, %eax         // FreeBSD sigreturn
    syscall
    movl $127, %edi         // invalid context
    movl $1, %eax           // _exit
    syscall
    ud2
sigtramp_end:
.section .note.GNU-stack,"",@progbits
