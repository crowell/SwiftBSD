// Test-only FreeBSD EL0 fixture. Each side keeps just its own endpoint.
// A child failure also fails the parent's wait4 status check.
.text
.Lstart:
.macro checked number, result
    mov x8, #\number
    svc #0
    b.cs .Lbad
    cmp x0, #\result
    b.ne .Lbad
.endm
.macro close_fd fd
    mov x0, \fd
    checked 6, 0
.endm
.macro send_word fd, word
    mov x0, \fd
    adr x1, \word
    mov x2, #4
    checked 4, 4
.endm
.macro receive_word fd, word
    mov x0, \fd
    add x1, x22, #8
    mov x2, #4
    checked 3, 4
    ldr w9, [x22, #8]
    ldr w10, \word
    cmp w9, w10
    b.ne .Lbad
.endm

    ldr x22, =RW_PAGE
    mov x0, #1                  // AF_UNIX
    mov x1, #1                  // SOCK_STREAM
    mov x2, #0
    mov x3, x22                 // int sv[2]
    checked 135, 0              // socketpair
    ldp w19, w20, [x22]
    cmp w19, #3
    b.lt .Lbad
    cmp w20, #3
    b.lt .Lbad
    cmp w19, w20
    b.eq .Lbad

    mov x8, #2                  // fork
    svc #0
    b.cs .Lbad
    cbnz x0, .Lparent
    close_fd x19
    receive_word x20, .Lping
    send_word x20, .Lpong
    close_fd x20
    mov x0, #37
    b .Lexit

.Lparent:
    mov x21, x0
    close_fd x20
    send_word x19, .Lping
    receive_word x19, .Lpong
    mov x0, x19
    add x1, x22, #8
    mov x2, #4
    checked 3, 0                // EOF after the peer's last close
    close_fd x19

    mov x0, x21
    add x1, x22, #8
    mov x2, #0
    mov x3, #0
    mov x8, #7                  // wait4(child, &status, 0, NULL)
    svc #0
    b.cs .Lbad
    cmp x0, x21
    b.ne .Lbad
    ldr w9, [x22, #8]
    mov w10, #(37 << 8)
    cmp w9, w10
    b.ne .Lbad

    mov x0, #1
    adr x1, .Lmessage
    mov x2, #14
    checked 4, 14
    mov x0, #0
.Lexit:
    mov x8, #1
    svc #0
.Lbad:
    brk #0
.Lping:
    .ascii "PING"
.Lpong:
    .ascii "PONG"
.Lmessage:
    .ascii "SOCKETPAIR_OK\n"
    .ltorg
    .long .Lbad - .Lstart
