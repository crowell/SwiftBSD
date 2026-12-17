// Run only in disposable guests booted with kern.racct.enable=1.
#include <sys/param.h>
#include <sys/sysctl.h>
#include <sys/rctl.h>
#include <sys/wait.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "rctl line %d: %s, errno %d\n", __LINE__, #x, errno); \
    return 1; } } while (0)
#define CALL(fn, s) fn(s, strlen(s) + 1, out, sizeof(out))
#define CHANGE(fn, s) fn(s, strlen(s) + 1, NULL, 0)

static char subject[64], rule[128], out[4096];

static void
identify(void)
{
    snprintf(subject, sizeof(subject), "process:%d", getpid());
    snprintf(rule, sizeof(rule), "%s:nthr:deny=1", subject);
}

static void *
worker(void *arg)
{
    if (CALL(rctl_get_racct, subject) || !strstr(out, ",nthr=2,"))
        return subject;
    return NULL;
}

static int
child(void)
{
    identify();
    CHECK(CALL(rctl_get_limits, subject) == 0 && !strcmp(out, rule));
    CHECK(CHANGE(rctl_remove_rule, subject) == 0);
    CHECK(CALL(rctl_get_rules, subject) == 0 && out[0] == 0);
    CHECK(setuid(65534) == 0);
    CHECK(CHANGE(rctl_add_rule, rule) == -1 && errno == EPERM);
    CHECK(CALL(rctl_get_racct, subject) == -1 && errno == EPERM);
    return 0;
}

int
main(void)
{
    int enabled = 0, status;
    size_t len = sizeof(enabled);
    char alternate[128];
    pthread_t th;
    void *result;
    identify();
    CHECK(sysctlbyname("kern.racct.enable", &enabled, &len, NULL, 0) == 0 && enabled);
    CHECK(CALL(rctl_get_racct, subject) == 0);
    CHECK(strstr(out, ",maxproc=1,") && strstr(out, ",nthr=1,"));
    CHECK(rctl_get_racct(subject, 0, out, sizeof(out)) == -1 && errno == EINVAL);
    CHECK(rctl_get_racct(subject, strlen(subject), out, sizeof(out)) == -1 && errno == ENAMETOOLONG);
    CHECK(rctl_get_racct(subject, 4097, out, sizeof(out)) == -1 && errno == E2BIG);
    CHECK(rctl_get_racct(subject, strlen(subject) + 1, out, 3) == -1 && errno == ERANGE);
    CHECK(CALL(rctl_get_racct, "process:99999") == -1 && errno == ESRCH);
    CHECK(CALL(rctl_get_rules, subject) == 0 && out[0] == 0);
    CHECK(CHANGE(rctl_add_rule, subject) == -1 && errno == EINVAL);
    CHECK(CHANGE(rctl_remove_rule, rule) == -1 && errno == ESRCH);
    snprintf(alternate, sizeof(alternate), "%s:nthr:deny=3/process", subject);
    CHECK(CHANGE(rctl_add_rule, alternate) == 0);
    CHECK(CHANGE(rctl_add_rule, rule) == 0);
    CHECK(CHANGE(rctl_add_rule, rule) == 0);
    CHECK(CHANGE(rctl_remove_rule, alternate) == -1 && errno == ESRCH);
    CHECK(CALL(rctl_get_rules, alternate) == 0 && out[0] == 0);
    CHECK(CALL(rctl_get_rules, subject) == 0 && !strcmp(out, rule));
    CHECK(CALL(rctl_get_rules, "") == 0 && !strcmp(out, rule));
    CHECK(CALL(rctl_get_limits, subject) == 0 && !strcmp(out, rule));
    CHECK(rctl_get_limits(subject, strlen(subject) + 1, out, 3) == -1 && errno == ERANGE);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) _exit(child());
    CHECK(waitpid(pid, &status, 0) == pid && status == 0);
    CHECK(pthread_create(&th, NULL, worker, NULL) == EAGAIN);
    CHECK(CHANGE(rctl_remove_rule, rule) == 0);
    CHECK(CALL(rctl_get_limits, subject) == 0 && out[0] == 0);
    CHECK(pthread_create(&th, NULL, worker, NULL) == 0);
    CHECK(pthread_join(th, &result) == 0 && result == NULL);
    puts("rctl probe passed");
    return 0;
}
