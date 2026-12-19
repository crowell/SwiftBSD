#ifndef SWIFTBSD_DRIVER_LINUX_TYPES_H
#define SWIFTBSD_DRIVER_LINUX_TYPES_H

/* Use the freestanding compiler's ABI, including LLP64 for EFI. */
typedef __UINT8_TYPE__ u8;
typedef __UINT16_TYPE__ u16;
typedef __UINT32_TYPE__ u32;
typedef __UINT64_TYPE__ u64;
typedef __UINT32_TYPE__ uint32_t;
typedef __UINTPTR_TYPE__ uintptr_t;
typedef uintptr_t kernel_ulong_t;
typedef __SIZE_TYPE__ size_t;
typedef __PTRDIFF_TYPE__ ssize_t;
typedef _Bool bool;
#define true 1
#define false 0
#define NULL ((void *)0)
#define __packed __attribute__((packed))
#define BIT(n) (1u << (n))
#define REG_BIT(n) BIT(n)

#endif
