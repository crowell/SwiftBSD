// Check the versioned LP64 on-disk trace format with the release headers.
#include <sys/types.h>
#include <sys/ktrace.h>
#include <sys/thr.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "utrace line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)

int
main(void)
{
    const char path[] = "/tmp/utrace.out";
    unsigned char data[KTR_USER_MAXLEN], out[sizeof(data)];
    struct ktr_header h;
    long tid;
    pid_t pid = getpid();
    CHECK(thr_self(&tid) == 0);
    for (size_t i = 0; i < sizeof(data); ++i)
        data[i] = (unsigned char)(i * 37);

    // Disabled tracing ignores the buffer and its length.
    CHECK(utrace(NULL, sizeof(data) + 1) == 0);
    CHECK(ktrace(NULL, KTROP_CLEAR, 0, pid) == -1 && errno == EINVAL);
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0);
    CHECK(ktrace(path, KTROP_SET, KTRFAC_USER, pid) == 0);
    CHECK(utrace(NULL, 1) == -1 && errno == EFAULT);
    CHECK(utrace(NULL, sizeof(data) + 1) == -1 && errno == EINVAL);
    CHECK(utrace(data, 7) == 0 && utrace(data, sizeof(data)) == 0);
    CHECK(ktrace(NULL, KTROP_CLEAR, KTRFAC_USER, pid) == 0);
    CHECK(utrace(NULL, 1) == 0 && utrace(data, 7) == 0);

    // A short first record forces the next header to an unaligned offset.
    for (int i = 0; i < 2; ++i) {
        size_t n = i == 0 ? 7 : sizeof(data);
        CHECK(read(fd, &h, sizeof(h)) == sizeof(h));
        CHECK(h.ktr_version == KTR_VERSION1);
        CHECK(h.ktr_type == (KTR_VERSIONED | KTR_USER));
        CHECK(h.ktr_pid == pid && h.ktr_tid == tid && h.ktr_cpu == 0);
        CHECK(strncmp(h.ktr_comm, "utrace-probe", sizeof(h.ktr_comm)) == 0);
        CHECK(h.ktr_time.tv_nsec >= 0 && h.ktr_time.tv_nsec < 1000000000);
        CHECK(h.ktr_len == n && read(fd, out, n) == n);
        CHECK(memcmp(out, data, n) == 0);
    }
    CHECK(read(fd, &h, sizeof(h)) == 0);
    CHECK(close(fd) == 0 && unlink(path) == 0);
    puts("utrace probe passed");
    return 0;
}
