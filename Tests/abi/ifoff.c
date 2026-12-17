// Enable FreeBSD's interface policy only in an isolated QEMU guest.
#include <sys/types.h>
#include <sys/param.h>
#include <sys/linker.h>
#include <sys/mac.h>
#include <sys/module.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "ifoff line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    goto done; } } while (0)
#define ERROR(e, n) CHECK((e) == -1 && errno == (n))
#define KEY(field) "security.mac.ifoff." field

static int
get(const char *name)
{
    int value = -1;
    size_t len = sizeof(value);
    return sysctlbyname(name, &value, &len, NULL, 0) == 0 && len == sizeof(value) ? value : -1;
}

static int
set(const char *name, int value)
{
    int old = -1;
    size_t len = sizeof(old);
    return sysctlbyname(name, &old, &len, &value, sizeof(value)) == 0 &&
        len == sizeof(old) ? old : -1;
}

static int
unprivileged(int file)
{
    int status;
    pid_t pid = fork();
    if (pid == 0) {
        if (setuid(65534) != 0)
            _exit(1);
        if (kldload("mac_ifoff") != -1 || errno != EPERM)
            _exit(2);
        if (kldunload(file) != -1 || errno != EPERM)
            _exit(3);
        if (set(KEY("enabled"), 0) != -1 || errno != EPERM)
            _exit(4);
        _exit(0);
    }
    return pid > 0 && waitpid(pid, &status, 0) == pid && status == 0;
}

int
main(void)
{
    char ident[64];
    size_t len = sizeof(ident);
    const char *reference = getenv("STOCK_FREEBSD_TEST");
    int stock = reference && !strcmp(reference, "1");
    int file = -1, ok = 0, s = -1;
    struct module_stat module = {.version = sizeof(module)};
    struct kld_file_stat image = {.version = sizeof(image)};
    if (!stock && (sysctlbyname("kern.ident", ident, &len, NULL, 0) < 0 ||
        len != sizeof("SwiftBSD") || memcmp(ident, "SwiftBSD", len) != 0))
        return 1;

    // Single-user GENERIC needs lo0 configured. SwiftBSD's ABI image
    // has no network driver. Its network profile runs the same checks
    // with a NIC and also exercises the stock kldload, sysctl and ping.
    if (stock)
        CHECK(system("/sbin/ifconfig lo0 inet 127.0.0.1/8 up") == 0);
    CHECK(mac_is_present("ifoff") == 0);
    ERROR(kldfind("mac_ifoff.ko"), ENOENT);
    ERROR(kldunloadf(999999, 8), EINVAL);
    ERROR(kldunload(999999), ENOENT);
    file = kldload("mac_ifoff");
    CHECK(file > 0 && mac_is_present("ifoff") == 1);
    CHECK(kldfind("mac_ifoff.ko") == file && kldfind("mac_ifoff") == file);
    ERROR(kldload("mac_ifoff.ko"), EEXIST);
    CHECK(kldstat(file, &image) == 0 && image.id == file && image.size > 0);
    CHECK(!strcmp(image.name, "mac_ifoff.ko") && image.refs == 1);
    int mid = kldfirstmod(file);
    CHECK(mid > 0 && mid == modfind("mac_ifoff") && modfnext(mid) == 0);
    CHECK(modstat(mid, &module) == 0 && module.id == mid && module.refs == 1);
    CHECK(!strcmp(module.name, "mac_ifoff"));
    CHECK(get(KEY("enabled")) == 1 && get(KEY("lo_enabled")) == 1);
    CHECK(get(KEY("other_enabled")) == 0 && get(KEY("bpfrecv_enabled")) == 0);
    CHECK(unprivileged(file) && get(KEY("enabled")) == 1);
    CHECK(set(KEY("other_enabled"), 1) == 0 && get(KEY("other_enabled")) == 1);

    s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s >= 0) {
        char c;
        struct pollfd ready = {.fd = s, .events = POLLIN};
        struct sockaddr_in sa = {.sin_len = sizeof(sa), .sin_family = AF_INET,
            .sin_port = htons(33033), .sin_addr = {htonl(INADDR_LOOPBACK)}};
        CHECK(bind(s, (void *)&sa, sizeof(sa)) == 0);
        CHECK(sendto(s, "a", 1, 0, (void *)&sa, sizeof(sa)) == 1);
        CHECK(poll(&ready, 1, 2000) == 1 && (ready.revents & POLLIN));
        CHECK(recv(s, &c, 1, MSG_DONTWAIT) == 1 && c == 'a');
        CHECK(set(KEY("lo_enabled"), 0) == 1);
        ERROR(sendto(s, "b", 1, 0, (void *)&sa, sizeof(sa)), EPERM);
        ERROR(recv(s, &c, 1, MSG_DONTWAIT), EAGAIN);
        CHECK(set(KEY("enabled"), 0) == 1);
        CHECK(sendto(s, "c", 1, 0, (void *)&sa, sizeof(sa)) == 1);
        CHECK(poll(&ready, 1, 2000) == 1 && (ready.revents & POLLIN));
        CHECK(recv(s, &c, 1, MSG_DONTWAIT) == 1 && c == 'c');
        puts("ifoff UDP passed");
    } else {
        CHECK(!stock && (errno == EAFNOSUPPORT || errno == ENOSYS || errno == ENETDOWN));
    }
    ERROR(kldunloadf(file, 8), EINVAL);
    CHECK(kldunload(file) == 0);
    file = -1;
    ERROR(modstat(mid, &module), ENOENT);
    ERROR(kldfind("mac_ifoff"), ENOENT);
    CHECK(mac_is_present("ifoff") == 0);
    file = kldload("mac_ifoff.ko");
    CHECK(file > 0 && get(KEY("other_enabled")) == 0 && get(KEY("enabled")) == 1);
    CHECK(kldunloadf(file, LINKER_UNLOAD_NORMAL) == 0);
    file = -1;
    CHECK(mac_is_present("ifoff") == 0);
    puts("ifoff probe passed");
    ok = 1;
done:
    if (file > 0) kldunload(file);
    if (s >= 0) close(s);
    return !ok;
}
