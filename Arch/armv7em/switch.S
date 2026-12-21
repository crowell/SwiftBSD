// Hardware saves r0-r3, r12, LR, PC and xPSR on the thread's PSP. Keep
// r4-r11 on MSP until C validates the outgoing stack, including on faults.
.syntax unified
.thumb
.text
.global task_switch
.type task_switch,%function
.thumb_func
task_switch:
    mrs r0, psp
    stmdb sp!, {r4-r11}
    mov r1, sp
    bl select_stack
    add sp, sp, #32
    ldmia r0!, {r4-r11}
    msr psp, r0
    ldr r1, =thread_control
    ldr r1, [r1]
    msr control, r1
    isb
    ldr lr, =0xfffffffd
    bx lr
.size task_switch, .-task_switch

.global svc_entry
.type svc_entry,%function
.thumb_func
svc_entry:
    mrs r0, psp
    mov r1, lr
    b user_svc
.size svc_entry, .-svc_entry

.global fault_entry
.type fault_entry,%function
.thumb_func
fault_entry:
    mov r0, lr
    b user_fault
.size fault_entry, .-fault_entry
