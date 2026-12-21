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
#define M_ENAMETOOLONG 63
#define M_ENOSYS 78
