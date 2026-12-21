// SwiftBSD-M v1. SVC #1, r0 = number or signed return value, r1..r3 = arguments.
// Paths are counted ASCII bytes, excluding any NUL. Errors return -M_E*.
#pragma once
#define M_SYS_EXIT    1
#define M_SYS_WRITE   2
#define M_SYS_READ    3
#define M_SYS_OPEN    4
#define M_SYS_CLOSE   5
#define M_SYS_SLEEP   6
#define M_SYS_GETPID  7
#define M_SYS_UPTIME  8
#define M_SYS_YIELD   9

#define M_O_RDONLY 0
#define M_O_TRUNC  1
#define M_O_APPEND 2
#define M_PATH_MAX 63
#define M_IO_MAX   256
#define M_FD_MAX   8

#define M_EPERM 1
#define M_ENOENT 2
#define M_ESRCH 3
#define M_EIO 5
#define M_ENOEXEC 8
#define M_EBADF 9
#define M_EAGAIN 11
#define M_ENOMEM 12
#define M_EACCES 13
#define M_EFAULT 14
#define M_EBUSY 16
#define M_EEXIST 17
#define M_ENODEV 19
#define M_ENOTDIR 20
#define M_EISDIR 21
#define M_EINVAL 22
#define M_EMFILE 24
#define M_EFBIG 27
#define M_ENOSPC 28
#define M_EROFS 30
#define M_EPIPE 32
#define M_ENAMETOOLONG 63
#define M_ENOSYS 78

// The built-in httpd gets one request at a time. The reply uses the
// returned token, with M_HTTP_FINAL set on the last write.
#define M_SYS_HTTP_RECV 10
#define M_SYS_HTTP_SEND 11
#define M_SYS_SNAPSHOT 12
#define M_SYS_UNLINK 13
#define M_SYS_DIR 14
#define M_HTTP_FINAL 0x80000000u
#define M_HTTP_HEADER 1536
#define M_HTTP_CHUNK 1024
#define M_IMU_FIELDS 6
#define M_AUDIO_FIELDS 18
#define M_TASK_COUNT 8
#define M_FILE_COUNT 32
struct m_task { unsigned pid, kind, sleeping, runs, work; };
struct m_file { unsigned size; unsigned char path[M_PATH_MAX+1]; };
struct m_snapshot {
    unsigned ms, led, rx, tx;
    int adc;
    int imu_ready, audio_ready;
    int imu[M_IMU_FIELDS], audio[M_AUDIO_FIELDS];
    struct m_task tasks[M_TASK_COUNT];
    struct m_file files[M_FILE_COUNT];
};

#define M_EINTR 4
#define M_SYS_RUN 15
#define M_SYS_GETCWD 16
#define M_SYS_CHDIR 17
#define M_SYS_TTY 18
#define M_SYS_INTERRUPTED 19

// Synchronous spawn/wait for an unprivileged shell. No user pointers.
// argv contains the concatenated NUL-terminated words of all stages.
#define M_STAGES 3
#define M_ARGS 16
#define M_WORDS 512
#define M_CAPTURE 256
struct m_pipeline {
    unsigned count, argc[M_STAGES], append, capture;
    char input[M_PATH_MAX+1], output[M_PATH_MAX+1];
    char argv[M_WORDS], result[M_CAPTURE];
};
