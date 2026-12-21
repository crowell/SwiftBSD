#pragma once
#include "mabi.h"

// The ARM EABI carries these four arguments in r0..r3.
int m_call(unsigned number, unsigned a, unsigned b, unsigned c);
void m_exit(int status) __attribute__((noreturn));
void m_test_readonly(void);
static inline unsigned m_thread_control(void) {
    unsigned value;
    __asm__ volatile("mrs %0, control" : "=r"(value));
    return value;
}

static inline int m_open(const unsigned char *path, unsigned flags, unsigned length) {
    return m_call(M_SYS_OPEN, (unsigned)path, flags, length);
}
static inline int m_read(int fd, unsigned char *p, unsigned count) {
    return m_call(M_SYS_READ, fd, (unsigned)p, count);
}
static inline int m_write(int fd, const unsigned char *p, unsigned count) {
    return m_call(M_SYS_WRITE, fd, (unsigned)p, count);
}
