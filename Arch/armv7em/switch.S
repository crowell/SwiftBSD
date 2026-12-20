// PendSV runs on MSP. Thread mode uses one PSP per task, with the basic
// eight-word exception frame pushed by the Cortex-M. The port is soft-float.
.syntax unified
.thumb
.text
.global task_switch
.type task_switch,%function
.thumb_func
task_switch:
    mrs r0, psp
    cbz r0, 1f                     // first dispatch abandons the reset stack
    stmdb r0!, {r4-r11}
1:  bl select_stack
    ldmia r0!, {r4-r11}
    msr psp, r0
    isb
    ldr lr, =0xfffffffd             // return to thread mode using PSP
    bx lr
.size task_switch, .-task_switch
