// Validate the native control-flow walker separately from command expansion,
// process creation, and terminal I/O.
#include "sh_list.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

unsigned char sh_workspace[1536];

static char logbuf[1024], expanded[128], variable[32];
static unsigned used, loops, words, checks;
static int status, stopped, validating;

static void record(const char *s) {
    assert(!validating);
    size_t n = strlen(s);
    assert(used + n < sizeof logbuf);
    memcpy(logbuf + used, s, n + 1);
    used += (unsigned)n;
}

int sh_stop(void) {
    assert(!validating);
    assert(++checks < 5000);
    return stopped;
}
int sh_status(void) { assert(!validating); return status; }
void sh_set_status(int value) { assert(!validating); status = value; }

int sh_command(const char *start, unsigned len) {
    char cmd[256];
    assert(len && len < sizeof cmd);
    memcpy(cmd, start, len);
    cmd[len] = 0;
    record(cmd);
    record(";");
    if (!strcmp(cmd, "bad")) return 3;
    if (!strcmp(cmd, "more")) return loops++ < 2 ? 0 : 1;
    if (!strcmp(cmd, "ready")) return loops++ >= 2 ? 0 : 1;
    if (!strcmp(cmd, "quit")) { stopped = 1; return 42; }
    if (!strcmp(cmd, "last")) assert(status == 3);
    return 0;
}

int sh_assign(const char *name, unsigned n, const char *value) {
    char key[16];
    assert(n && n < sizeof key);
    memcpy(key, name, n);
    key[n] = 0;
    if (!strcmp(key, "full")) return -1;
    record(key);
    record("=");
    record(value);
    record(";");
    if (!strcmp(key, "i")) {
        assert(strlen(value) < sizeof variable);
        strcpy(variable, value);
    }
    return 0;
}

// Stub shell expansion. Inputs include raw quote and substitution syntax.
int sh_words(const char *raw, unsigned n, char *out, unsigned capacity) {
    assert(!validating && n < sizeof expanded);
    ++words;
    memcpy(expanded, raw, n);
    expanded[n] = 0;
    if (!strcmp(expanded, "too_big")) return -1;
    if (!strcmp(expanded, "fill")) {
        if (!capacity) return -1;
        memset(out, 'x', capacity);
        return 1; // Missing terminator must be rejected by the walker.
    }
    if (!strcmp(expanded, "nothing")) return 0;
    if (!strcmp(expanded, "$i")) strcpy(expanded, variable);
    if (!strcmp(expanded, "'two words' \"\" $(foo; bar)")) {
        static const char values[] = "two words\0\0three";
        assert(sizeof values <= capacity);
        memcpy(out, values, sizeof values);
        return 3;
    }
    if (strlen(expanded) + 1 > capacity) return -1;
    strcpy(out, expanded);
    int count = 1;
    for (unsigned i = 0; i < strlen(expanded); ++i) {
        if (out[i] == ' ') { out[i] = 0; ++count; }
    }
    return count;
}

static void reset(void) {
    logbuf[0] = variable[0] = expanded[0] = 0;
    used = loops = words = checks = 0;
    stopped = 0;
    status = 17;
}

static void check(const char *script, const char *trace, int last) {
    reset();
    validating = 1;
    assert(!sh_list(script, 0));
    validating = 0;
    int result = sh_list(script, 1);
    if (result || strcmp(trace, logbuf) || status != last)
        fprintf(stderr, "script %s\ntrace %s\nparse %d status %d\n", script, logbuf, result, status);
    assert(result == 0 && !strcmp(trace, logbuf) && status == last);
}

static void invalid(const char *script, int error) {
    reset();
    validating = 1;
    int rc = sh_list(script, 0);
    if (rc != error) fprintf(stderr, "parse %d, expected %d, script %s\n", rc, error, script);
    assert(rc == error);
    assert(sh_list(script, 1) == error);
    validating = 0;
    assert(!used && status == 17);
}

int main(void) {
    check(" \n \t # nothing && bad\n", "", 17);
    check("a; b  # c; d\r\ne#f\n\n g; # trailing", "a;b;e#f;g;", 0);
    check("echo '$x; if' \"a && b\" a\\|b \\# c\\ d|wc -c>out",
          "echo '$x; if' \"a && b\" a\\|b \\# c\\ d|wc -c>out;", 0);
    check("echo \"$(echo ');' $(ok || bad))\"; cat<in |\n wc >>file",
          "echo \"$(echo ');' $(ok || bad))\";cat<in |\n wc >>file;", 0);
    check("echo if then for do done ! || never; 'while' until",
          "echo if then for do done !;'while' until;", 0);
    check("ok || bad && next; bad && never ||\n# note\nlast", "ok;next;bad;last;", 0);
    check("! bad && yes; ! ok || recover; ! ok", "bad;yes;ok;recover;ok;", 1);
    check("bad && if ok; then x; else y; fi || last", "bad;last;", 0);
    check("if bad; then no; elif ok; then yes; elif ok; then no; else no; fi", "bad;ok;yes;", 0);
    check("if bad\nthen no\nelif bad; then no; else bad; fi", "bad;bad;bad;", 3);
    check("if bad; then never; fi", "bad;", 0);
    check("if ok; then if bad; then never; else yes; fi; fi && after", "ok;bad;yes;after;", 0);
    check("for _i1 in 'two words' \"\" $(foo; bar); do show; done",
          "_i1=two words;show;_i1=;show;_i1=three;show;", 0);
    assert(words == 1);
    check("for i in red blue; do for j in $i; do show; done; done",
          "i=red;j=red;show;i=blue;j=blue;show;", 0);
    assert(words == 3);
    check("for i in; do never; done", "", 0);
    check("for i\nin nothing\ndo never\ndone", "", 0);
    check("ok || for i in too_big; do never; done", "ok;", 0);
    assert(!words);
    check("while more; do bad; done", "more;bad;more;bad;more;", 3);
    check("until ready; do body; done; after", "ready;body;ready;body;ready;after;", 0);
    check("while bad; do no; done", "bad;", 0);
    check("while ok; do if ok; then quit; fi; done; no", "ok;ok;quit;", 42);
    check("for i in a b; do quit; done; no", "i=a;quit;", 42);
    check("if ok; then while bad; do until ok; do for i in x; do x; done; done; done; fi",
          "ok;bad;", 0);

    const char *partial[] = {
        "ok; 'unfinished", "ok; echo \"x\n", "ok; echo x\\", "ok; echo \\\n",
        "ok; echo $(x", "ok; a &&\n", "ok; a || # note\n", "ok; cat |\n", "ok; !",
        "ok; if x\n", "ok; if x; then\n", "ok; if x; then y; else z\n",
        "ok; for i in a b\n", "ok; for i in a; do x\n", "ok; while x; do\n",
        "ok; until x; do if y; then z; fi\n", NULL
    };
    for (unsigned i = 0; partial[i]; ++i) invalid(partial[i], 1);
    const char *bad[] = {
        "ok; ; x", "ok;;", "ok &", "ok; done", "ok; if ; then echo; fi", "ok; if x; fi",
        "ok; if x; then fi", "ok; if x; then y; else z; elif bad; then y; fi",
        "ok; for 5bad in x; do y; done", "ok; for i in a | b; do c; done",
        "ok; while x; do done", "ok; until x; then y; done", "ok; a && ; x",
        "ok; a | | b", "ok; a | fi", "ok; cat 2>&1", "ok; x >a | y", "ok; x|y <a",
        "ok; a <<b", "ok; a >\n", "ok; x >a >>b", "ok; a )", "ok; (a)", NULL
    };
    for (unsigned i = 0; bad[i]; ++i) invalid(bad[i], -1);
    invalid("ok; a|b|c|d", -2);
    invalid("ok; x a b c d e f g h i j k l m n o p", -2);
    invalid("ok; if a; then if b; then if c; then if d; then if e; then f; fi; fi; fi; fi; fi", -2);
    invalid("ok; x $($($($($(x)))))", -2);
    reset();
    assert(sh_list("for x in too_big; do no; done", 1) == -2);
    assert(sh_list("for x in fill; do no; done", 1) == -2);
    assert(sh_list("for full in a; do no; done", 1) == -2);
    assert(!used);
    puts("Native sh lists, short circuit, quoting, loops, branches, interruption and limits passed");
}
