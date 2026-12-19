// Compare legacy ptrace word transfers, including a cross-page word, with
// stock FreeBSD. The child opts in and remains stopped during all transfers.
#include <sys/mman.h>
#include <sys/ptrace.h>
#include <sys/wait.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define CHECK(ok) do { if (!(ok)) { \
    fprintf(stderr, "ptrace words failed at line %d errno=%d status=0x%x\n", \
        __LINE__, errno, status); exit(1); \
} } while (0)

int main(void)
{
    int status = 0;
    long page = sysconf(_SC_PAGESIZE);
    CHECK(page >= 4096);
    unsigned char *region = mmap(NULL, (size_t)page * 2, PROT_READ | PROT_WRITE,
                                 MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(region != MAP_FAILED);
    unsigned char *word = region + page - 2;
    word[0] = 0x44; word[1] = 0x33; word[2] = 0x22; word[3] = 0x11;
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        if (ptrace(PT_TRACE_ME, 0, NULL, 0) != 0 || raise(SIGSTOP) != 0)
            _exit(1);
        pause();
        _exit(1);
    }
    CHECK(waitpid(child, &status, 0) == child && WIFSTOPPED(status));
    CHECK(ptrace(PT_READ_D, child, (caddr_t)word, 0) == 0x11223344);
    CHECK(ptrace(PT_READ_I, child, (caddr_t)word, 0) == 0x11223344);
    CHECK(ptrace(PT_WRITE_D, child, (caddr_t)word, 0x55667711) == 0);
    CHECK(ptrace(PT_READ_D, child, (caddr_t)word, 0) == 0x55667711);
    CHECK(ptrace(PT_WRITE_I, child, (caddr_t)word, 0x12345678) == 0);
    CHECK(ptrace(PT_READ_I, child, (caddr_t)word, 0) == 0x12345678);
    CHECK(word[0] == 0x44 && word[1] == 0x33 && word[2] == 0x22 && word[3] == 0x11);
    errno = 0;
    CHECK(ptrace(PT_READ_D, child, (caddr_t)0, 0) == -1 && errno == ENOMEM);
    CHECK(ptrace(PT_KILL, child, (caddr_t)1, 0) == 0);
    CHECK(waitpid(child, &status, 0) == child && WIFSIGNALED(status) &&
          WTERMSIG(status) == SIGKILL);
    CHECK(munmap(region, (size_t)page * 2) == 0);
    puts("ptracewords probe passed");
    return 0;
}
