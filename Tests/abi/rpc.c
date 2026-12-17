// FreeBSD 15.2 GENERIC with no NFS mounts, exports, lockd or rpc.statd.
// Run exclusively in the disposable test guest. Register only a loopback
// nfsuserd endpoint and remove it before leaving the privileged phase.
#include <sys/param.h>
#include <sys/module.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <nfs/nfssvc.h>
#include <fs/nfs/nfsproto.h>
#include <fs/nfs/nfsport.h>
#include <fs/nfs/nfskpiport.h>
#include <fs/nfs/nfs.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(e) do { if (!(e)) { \
    fprintf(stderr, "rpc line %d failed (%s), errno %d\n", __LINE__, #e, errno); \
    return 1; } } while (0)
#define ERROR(e, code) CHECK((e) == -1 && errno == (code))
#define CALL(flags, arg) syscall(SYS_nfssvc, (flags), (arg))
#define STATS (NFSSVC_GETSTATS | NFSSVC_NEWSTRUCT)

_Static_assert(sizeof(struct ext_nfsstats) == 564, "old stats");
_Static_assert(sizeof(struct nfsstatsov1) == 4344, "ov1 stats");
_Static_assert(sizeof(struct nfsstatsv1) == 5272, "v1 stats");
_Static_assert(sizeof(struct nfsuserd_args) == 4, "nfsuserd args");
_Static_assert(sizeof(struct nfsd_dumpclients) == 1076, "dump clients");
_Static_assert(sizeof(struct nfsd_dumplocks) == 2120, "dump locks");

static int
empty(unsigned char *p, size_t size)
{
    for (size_t i = 0; i < size; i++)
        if (p[i] != 0)
            return 0;
    return p[size] == 0x5a;
}

static int
stats(int version, size_t size, int reset)
{
    unsigned char buf[sizeof(struct nfsstatsv1) + 1];
    memset(buf, 0x5a, sizeof(buf));
    memcpy(buf, &version, sizeof(version));
    CHECK(CALL((version ? STATS : NFSSVC_GETSTATS) | reset, buf) == 0);
    // GENERIC uses the supplied version only on input. All counters,
    // including the leading version word, are zero on a fresh guest.
    CHECK(empty(buf, size));
    return 0;
}

int
main(void)
{
    struct nfsuserd_args endpoint = { .nuserd_family = AF_INET, .nuserd_port = htons(22345) };
    struct nfscl_dumpmntopts mount = { .ndmnt_fname = "/", .ndmnt_blen = 512 };
    unsigned char buf[sizeof(struct nfsd_dumplocks) + 1];
    struct nfsd_dumplist clients = { .ndl_size = 1, .ndl_list = buf };
    struct nfsd_dumplocklist locks = { .ndllck_size = 1, .ndllck_fname = "/", .ndllck_list = buf };
    int version = 999, status;
    pid_t child;

    CHECK(signal(SIGSYS, SIG_IGN) != SIG_ERR);
    CHECK(modfind("nfscommon") > 0 && modfind("nfssvc") > 0);
    ERROR(CALL(0, NULL), EINVAL);
    ERROR(CALL(STATS, NULL), EFAULT);
    ERROR(CALL(STATS, &version), EPERM);
    CHECK(version == 999);
    ERROR(CALL(NFSSVC_GETSTATS, NULL), EFAULT);
    CHECK(stats(0, sizeof(struct ext_nfsstats), 0) == 0);
    CHECK(stats(NFSSTATS_OV1, sizeof(struct nfsstatsov1), NFSSVC_ZEROCLTSTATS) == 0);
    CHECK(stats(NFSSTATS_V1, sizeof(struct nfsstatsv1), NFSSVC_ZEROSRVSTATS) == 0);
    ERROR(CALL(NFSSVC_DUMPMNTOPTS, &mount), EINVAL);
    mount.ndmnt_fname = "/tmp/missing-rpc-mount";
    ERROR(CALL(NFSSVC_DUMPMNTOPTS, &mount), ENOENT);
    mount.ndmnt_blen = 255;
    ERROR(CALL(NFSSVC_DUMPMNTOPTS, &mount), EINVAL);
    ERROR(CALL(NFSSVC_FORCEDISM, "/"), EINVAL);
    memset(buf, 0x5a, sizeof(buf));
    CHECK(CALL(NFSSVC_DUMPCLIENTS, &clients) == 0 && empty(buf, sizeof(struct nfsd_dumpclients)));
    clients.ndl_size = 0;
    ERROR(CALL(NFSSVC_DUMPCLIENTS, &clients), EPERM);
    memset(buf, 0x5a, sizeof(buf));
    CHECK(CALL(NFSSVC_DUMPLOCKS, &locks) == 0 && empty(buf, sizeof(struct nfsd_dumplocks)));
    locks.ndllck_fname = "/tmp/missing-rpc-mount";
    ERROR(CALL(NFSSVC_DUMPLOCKS, &locks), ENOENT);
    locks.ndllck_size = NFSRV_MAXDUMPLIST + 1;
    ERROR(CALL(NFSSVC_DUMPLOCKS, &locks), EPERM);

    ERROR(CALL(NFSSVC_NFSUSERDPORT, NULL), EFAULT);
    CHECK(CALL(NFSSVC_NFSUSERDPORT | NFSSVC_NEWSTRUCT, &endpoint) == 0);
    CHECK((child = fork()) >= 0);
    if (child == 0) {
        errno = 0;
        int rc = CALL(NFSSVC_NFSUSERDPORT, &endpoint.nuserd_port);
        _exit(rc == -1 && errno == EPERM ? 0 : 1);
    }
    CHECK(waitpid(child, &status, 0) == child && status == 0);
    CHECK(CALL(NFSSVC_NFSUSERDDELPORT, NULL) == 0);
    CHECK(CALL(NFSSVC_NFSUSERDPORT, &endpoint.nuserd_port) == 0);
    CHECK(CALL(NFSSVC_NFSUSERDDELPORT, NULL) == 0);
    CHECK(CALL(NFSSVC_NFSUSERDDELPORT, NULL) == 0);

    // There is no RPC TLS upcall socket or local network status monitor.
    ERROR(syscall(SYS_rpctls_syscall, 0ULL), EPERM);
    ERROR(syscall(SYS_nlm_syscall, 0, 0, 0, NULL), EINVAL);
    CHECK(setuid(65534) == 0);
    CHECK(stats(NFSSTATS_V1, sizeof(struct nfsstatsv1), 0) == 0);
    ERROR(CALL(STATS | NFSSVC_ZEROCLTSTATS, NULL), EPERM);
    ERROR(CALL(NFSSVC_NFSUSERDPORT, NULL), EPERM);
    ERROR(CALL(NFSSVC_NFSUSERDDELPORT, NULL), EPERM);
    ERROR(CALL(NFSSVC_DUMPCLIENTS, NULL), EPERM);
    ERROR(syscall(SYS_rpctls_syscall, 0ULL), EPERM);
    ERROR(syscall(SYS_nlm_syscall, 0, 0, 0, NULL), EPERM);
    puts("rpc probe passed");
    return 0;
}
