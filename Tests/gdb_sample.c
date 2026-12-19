// A libc-free FreeBSD program with line tables for packaged GDB tests.
// It exits with the computed value so a debugger can confirm continuation.
__attribute__((noinline)) int add(int left, int right)
{
    volatile int value = left + right;
    return value;
}

__attribute__((noreturn)) static void kernel_exit(int value)
{
#if defined(__aarch64__)
    register long number __asm__("x8") = 1;
    register long argument __asm__("x0") = value;
    __asm__ volatile("svc #0" : : "r"(number), "r"(argument) : "memory");
#elif defined(__x86_64__)
    register long number __asm__("rax") = 1;
    register long argument __asm__("rdi") = value;
    __asm__ volatile("syscall" : "+r"(number) : "r"(argument) : "rcx", "r11", "memory");
#else
#error Unsupported debugger sample architecture
#endif
    __builtin_trap();
}

void _start(void)
{
    int result = add(2, 3);
    kernel_exit(result);
}
