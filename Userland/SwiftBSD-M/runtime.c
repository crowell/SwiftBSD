// Freestanding ARM startup. The kernel prepares PSP and maps both ELF segments.
#include "user.h"

extern int user_main(void);

__attribute__((naked)) int m_call(unsigned number, unsigned a, unsigned b, unsigned c) {
    __asm__ volatile("svc #1\nbx lr");
}

void m_exit(int status) {
    m_call(M_SYS_EXIT, status, 0, 0);
    __builtin_trap();
}

#define STACK_GUARD 0xa56fa900u
volatile unsigned __stack_chk_guard = STACK_GUARD;
static volatile unsigned started;

void __stack_chk_fail(void) { m_exit(126); }

__attribute__((section(".text.start"), noreturn)) void _start(void) {
    // Test both initialized data and zero-fill on every launch, including
    // a second run in the same slot after a task exits or is killed.
    if (__stack_chk_guard != STACK_GUARD || started) m_exit(125);
    started = 1;
    m_exit(user_main());
}

// Only fault.elf links this operation. The destination is its own rodata.
void m_test_readonly(void) {
    static const unsigned char marker = 0;
    __asm__ volatile("strb %1, [%0]" :: "r"(&marker), "r"(1u) : "memory");
}

void __aeabi_memclr(void *p, unsigned n) {
    unsigned char *out = p;
    while (n--) *out++ = 0;
}
void __aeabi_memclr4(void *, unsigned) __attribute__((alias("__aeabi_memclr")));
void __aeabi_memclr8(void *, unsigned) __attribute__((alias("__aeabi_memclr")));

void __aeabi_memcpy(void *to, const void *from, unsigned n) {
    unsigned char *dst = to;
    const unsigned char *src = from;
    while (n--) *dst++ = *src++;
}
void __aeabi_memcpy4(void *, const void *, unsigned) __attribute__((alias("__aeabi_memcpy")));
void __aeabi_memcpy8(void *, const void *, unsigned) __attribute__((alias("__aeabi_memcpy")));
