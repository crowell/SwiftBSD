// Host checks for the native serial shell's bounded argument parser.
#include "native_parse.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static void check_arg(const struct native_stage *s, unsigned i, const char *text) {
    assert(i < s->argc && !strcmp(s->argv[i], text));
    assert(s->argv[s->argc] == NULL);
}

int main(void) {
    struct native_plan p;
    memset(&p, 0xff, sizeof p);
    char line[] = " cat<'/tmp/in'|grep -i a\\ b | wc -l>>\"/tmp/out\" ";
    assert(!native_parse(line, &p));
    memset(line, 0, sizeof line); // Caller can immediately reuse its buffer.
    assert(p.count == 3 && p.append);
    assert(!strcmp(p.input, "/tmp/in") && !strcmp(p.output, "/tmp/out"));
    assert(p.stage[0].argc == 1 && p.stage[1].argc == 3 && p.stage[2].argc == 2);
    check_arg(p.stage, 0, "cat");
    check_arg(p.stage + 1, 0, "grep");
    check_arg(p.stage + 1, 1, "-i");
    check_arg(p.stage + 1, 2, "a b");
    check_arg(p.stage + 2, 0, "wc");
    check_arg(p.stage + 2, 1, "-l");

    assert(!native_parse("\te'c'\"h\"o '' \"\" \\|\\&\\;\\<\\> 'a\\b' \"a\\\"b\\\\c\\q\" pre'fix\t'\"word\" $x *", &p));
    assert(p.count == 1 && !p.append && !p.input && !p.output);
    assert(p.stage[0].argc == 9);
    check_arg(p.stage, 0, "echo");
    check_arg(p.stage, 1, "");
    check_arg(p.stage, 2, "");
    check_arg(p.stage, 3, "|&;<>");
    check_arg(p.stage, 4, "a\\b");
    check_arg(p.stage, 5, "a\"b\\c\\q");
    check_arg(p.stage, 6, "prefix\tword");
    check_arg(p.stage, 7, "$x");
    check_arg(p.stage, 8, "*");

    assert(!native_parse("</tmp/in > /tmp/out cat -n", &p));
    assert(!p.append && !strcmp(p.input, "/tmp/in") && !strcmp(p.output, "/tmp/out"));
    check_arg(p.stage, 1, "-n");
    assert(!native_parse("echo 'a;b && c || d >> e'|cat", &p));
    check_arg(p.stage, 1, "a;b && c || d >> e");

    const char *invalid[] = {
        "", "   ", "'' x", "echo 'a", "echo \"a", "echo a\\", "echo \"\\", "echo\n",
        "echo a && b", "echo &", "x; y", ";", "|x", "x|", "x||y", "x| |y", "a|b|c||d",
        "x|''", "x|>foo", "<foo", ">foo", "<", "cat << x", "cat <> x", "cat <''",
        "cat <x <y", "cat >", "cat > >x", "cat >>>x", "cat >x>>y", "cat >>x | y",
        "x|cat<in", "x|wc >''", "x|wc >x<y", "cat >>|y", "cat < x\ry", NULL
    };
    for (unsigned i = 0; invalid[i]; ++i) assert(native_parse(invalid[i], &p) == -1);
    assert(native_parse(NULL, &p) == -1 && native_parse("x", NULL) == -1);

    char limit[N_LINE + 2];
    memset(limit, 'z', N_LINE);
    limit[N_LINE] = 0;
    assert(!native_parse(limit, &p) && strlen(p.stage[0].argv[0]) == N_LINE);
    limit[N_LINE] = 'z';
    limit[N_LINE + 1] = 0;
    assert(native_parse(limit, &p) == -2);
    assert(native_parse("a|b|c|d", &p) == -2);
    assert(!native_parse("a|b|c 1 2 3 4 5 6 7 8 9 a b c d e f", &p));
    assert(p.stage[2].argc == N_ARGS);
    check_arg(p.stage + 2, N_ARGS - 1, "f");
    assert(native_parse("a|b|c 1 2 3 4 5 6 7 8 9 a b c d e f g", &p) == -2);
    puts("SwiftBSD-M native argv, quoting, redirects, pipelines and limits passed");
}
