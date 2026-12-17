// FreeBSD 15 LP64 atomic credentials, including sorted supplementary groups.
#include <sys/types.h>
#include <sys/ucred.h>
#include <errno.h>
#include <stdio.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "setcred line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

int
main(void)
{
    struct setcred c = SETCRED_INITIALIZER;
    uid_t r, e, s;
    gid_t gr, ge, gs, groups[4] = { 29, 41, 29, 13 };
    unsigned flags = SETCREDF_UID | SETCREDF_RUID | SETCREDF_SVUID |
        SETCREDF_GID | SETCREDF_RGID | SETCREDF_SVGID | SETCREDF_SUPP_GROUPS;
    c.sc_uid = 1001;
    c.sc_ruid = 1002;
    c.sc_svuid = 1003;
    c.sc_gid = 50;
    c.sc_rgid = 51;
    c.sc_svgid = 52;
    c.sc_supp_groups_nb = 4;
    CHECK(setcred(flags, &c, sizeof(c) - 1) == -1 && errno == EINVAL);
    CHECK(setcred(0x100, &c, sizeof(c)) == -1 && errno == EINVAL);
    CHECK(setcred(flags, &c, sizeof(c)) == -1 && errno == EFAULT);
    CHECK(geteuid() == 0 && getgid() == 0 && !issetugid());
    CHECK(setcred(SETCREDF_SVGID, &c, sizeof(c)) == 0 && issetugid());
    CHECK(getresgid(&gr, &ge, &gs) == 0 && gr == 0 && ge == 0 && gs == 52);
    c.sc_supp_groups = groups;
    CHECK(setcred(flags, &c, sizeof(c)) == 0);
    CHECK(getresuid(&r, &e, &s) == 0 && r == 1002 && e == 1001 && s == 1003);
    CHECK(getresgid(&gr, &ge, &gs) == 0 && gr == 51 && ge == 50 && gs == 52);
    CHECK(getgroups(4, groups) == 3 && groups[0] == 13 && groups[1] == 29 && groups[2] == 41);
    c.sc_gid = 70;
    CHECK(setcred(SETCREDF_GID, &c, sizeof(c)) == -1 && errno == EPERM);
    CHECK(getegid() == 50);
    puts("setcred probe passed");
    return 0;
}
