// Match libdevinfo's numeric generation/index requests using the release
// headers. GENERIC and SwiftBSD need not have the same drivers or topology.
#include <sys/param.h>
#include <sys/bus.h>
#include <sys/rman.h>
#include <sys/sysctl.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "bus line %d (%s), errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)

int
main(void)
{
    struct u_businfo info;
    struct u_device dev;
    struct u_rman rm;
    int mib[CTL_MAXNAME];
    size_t len = sizeof(info), n = nitems(mib);
    int roots = 0, processors = 0;
    CHECK(sysctlbyname("hw.bus.info", &info, &len, NULL, 0) == 0);
    CHECK(len == sizeof(info) && info.ub_version == BUS_USER_VERSION);
    CHECK(sysctlnametomib("hw.bus.devices", mib, &n) == 0 && n + 2 <= nitems(mib));
    mib[n] = info.ub_generation ^ 1;
    mib[n + 1] = 0;
    len = sizeof(dev);
    CHECK(sysctl(mib, n + 2, &dev, &len, NULL, 0) == -1 && errno == EINVAL);
    mib[n] = info.ub_generation;
    CHECK(sysctl(mib, n + 1, &dev, &len, NULL, 0) == -1 && errno == EINVAL);
    len = 0;
    CHECK(sysctl(mib, n + 2, NULL, &len, NULL, 0) == 0 && len == sizeof(dev));
    memset(&dev, 0xcc, sizeof(dev));
    len = 25; // through the low byte of dv_state
    CHECK(sysctl(mib, n + 2, &dev, &len, NULL, 0) == -1 && errno == ENOMEM);
    CHECK(dev.dv_handle != 0 && ((unsigned char *)&dev)[25] == 0xcc);

    int index;
    for (index = 0; index < 10000; ++index) {
        mib[n + 1] = index;
        len = sizeof(dev);
        if (sysctl(mib, n + 2, &dev, &len, NULL, 0) < 0) {
            CHECK(errno == ENOENT);
            break;
        }
        CHECK(len == sizeof(dev) && dev.dv_handle != 0 && dev.dv_handle != dev.dv_parent);
        if (dev.dv_parent == 0)
            ++roots;
        const char *field = dev.dv_fields;
        const char *end = field + sizeof(dev.dv_fields);
        for (int i = 0; i < 5; ++i) {
            const char *nul = memchr(field, 0, end - field);
            CHECK(nul != NULL);
            if (i == 2 && !strcmp(field, "cpu") && dev.dv_state == DS_ATTACHED)
                ++processors;
            field = nul + 1;
        }
    }
    CHECK(index > 1 && index < 10000 && roots == 1);
    if (getenv("STOCK_FREEBSD_TEST") == NULL) {
        int ncpu;
        len = sizeof(ncpu);
        CHECK(sysctlbyname("hw.ncpu", &ncpu, &len, NULL, 0) == 0 && processors >= ncpu);
    }

    n = nitems(mib);
    CHECK(sysctlnametomib("hw.bus.rman", mib, &n) == 0 && n + 3 <= nitems(mib));
    mib[n] = info.ub_generation;
    mib[n + 1] = 0;
    mib[n + 2] = -1;
    len = sizeof(rm);
    CHECK(sysctl(mib, n + 2, &rm, &len, NULL, 0) == -1 && errno == EINVAL);
    len = sizeof(rm);
    int result = sysctl(mib, n + 3, &rm, &len, NULL, 0);
    CHECK((result == 0 && len == sizeof(rm)) || (result == -1 && errno == ENOENT));
    puts("bus probe passed");
    return 0;
}
