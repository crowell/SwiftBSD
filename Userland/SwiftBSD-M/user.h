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

// The call waits in the kernel until a complete header or a free send
// buffer is available. The protected thread never touches USB directly.
static inline int m_request(unsigned char *data, unsigned capacity) {
    return m_call(M_SYS_HTTP_RECV, 0, (unsigned)data, capacity);
}
static inline int m_reply(unsigned token, const unsigned char *data, unsigned size) {
    return m_call(M_SYS_HTTP_SEND, token, (unsigned)data, size);
}
static inline int m_snapshot_read(struct m_snapshot *snapshot) {
    return m_call(M_SYS_SNAPSHOT, 0, (unsigned)snapshot, sizeof *snapshot);
}
static inline int m_sensor_value(const struct m_snapshot *s, unsigned audio, unsigned i) {
    return audio ? s->audio[i] : s->imu[i];
}
static inline struct m_task m_snapshot_task(const struct m_snapshot *s, unsigned index) {
    return s->tasks[index];
}
static inline unsigned char m_filename_byte(const struct m_snapshot *s, unsigned i, unsigned j) {
    return s->files[i].path[j];
}
static inline unsigned m_filesize(const struct m_snapshot *s, unsigned i) {
    return s->files[i].size;
}
