// BSM process identity only. None of these operations submits an audit record.
#include <sys/types.h>
#include <sys/wait.h>
#include <bsm/audit.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(test) do {                                                \
    if (!(test)) {                                                      \
        fprintf(stderr, "auditid line %d failed (%s), errno %d\n",      \
            __LINE__, #test, errno);                                    \
        return 1;                                                       \
    }                                                                   \
} while (0)

static auditinfo_addr_t identity = {
    .ai_auid = 2101,
    .ai_mask = { .am_success = 0x80000011, .am_failure = 0x24000031 },
    .ai_termid = { .at_port = 1234, .at_type = AU_IPv6, .at_addr = { 1, 2, 3, 4 } },
    .ai_asid = 4711,
    .ai_flags = 0x1020304050607080ULL
};

int
main(int argc, char **argv)
{
    auditinfo_t legacy = { 0 };
    auditinfo_addr_t actual;
    au_id_t id = 4101;
    if (argc == 2 && strcmp(argv[1], "exec") == 0) {
        identity.ai_auid = id;
        CHECK(getaudit_addr(&actual, sizeof(actual)) == 0);
        CHECK(memcmp(&actual, &identity, sizeof(actual)) == 0);
        CHECK(setuid(1001) == 0);
        CHECK(getauid(&id) == -1 && errno == EPERM);
        CHECK(setauid(&id) == -1 && errno == EPERM);
        CHECK(getaudit(&legacy) == -1 && errno == EPERM);
        CHECK(setaudit(&legacy) == -1 && errno == EPERM);
        CHECK(getaudit_addr(&actual, sizeof(actual)) == -1 && errno == EPERM);
        CHECK(setaudit_addr(&identity, sizeof(identity)) == -1 && errno == EPERM);
        CHECK(getaudit_addr(&actual, 0) == -1 && errno == EOVERFLOW);
        return 0;
    }
    CHECK(getaudit_addr(&actual, sizeof(actual) - 1) == -1 && errno == EOVERFLOW);
    // FreeBSD 15.2 reads a full object even when the setter length is short.
    CHECK(setaudit_addr(&identity, 0) == 0);
    CHECK(getaudit(&legacy) == -1 && errno == E2BIG);
    CHECK(getauid(&id) == 0 && id == 2101);
    actual = identity;
    actual.ai_termid.at_type = 7;
    CHECK(setaudit_addr(&actual, sizeof(actual)) == -1 && errno == EINVAL);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(getaudit_addr(&actual, sizeof(actual)) == 0);
        CHECK(memcmp(&actual, &identity, sizeof(actual)) == 0);
        id = 4101;
        CHECK(setauid(&id) == 0 && geteuid() == 0);
        execl(argv[0], argv[0], "exec", (char *)NULL);
        return 1;
    }
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(getauid(&id) == 0 && id == 2101);
    legacy = (auditinfo_t){
        .ai_auid = 88, .ai_mask = { 12, 27 }, .ai_termid = { 17, 0x0100007f }, .ai_asid = 111
    };
    CHECK(setaudit(&legacy) == 0);
    CHECK(getaudit_addr(&actual, sizeof(actual)) == 0);
    CHECK(actual.ai_termid.at_type == AU_IPv4 && actual.ai_termid.at_port == 17);
    CHECK(actual.ai_termid.at_addr[0] == 0x0100007f && !actual.ai_termid.at_addr[1]);
    CHECK(!actual.ai_termid.at_addr[2] && !actual.ai_termid.at_addr[3] && !actual.ai_flags);
    auditinfo_t roundtrip;
    CHECK(getaudit(&roundtrip) == 0 && memcmp(&legacy, &roundtrip, sizeof(legacy)) == 0);
    puts("auditid probe passed");
    return 0;
}
