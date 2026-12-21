#include "sh_glob.h"
#include "mabi.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static unsigned calls;

int m_dir(const char *path, unsigned index, char *name) {
    static const char *const tmp[] = {
        "z", ".dot", "c.txt", "a.txt", "ba", "b.txt", "a", "abcba", "ab", "a1", NULL
    };
    static const char *const root[] = { "tmp", "rescue", "bin", NULL };
    static const char *const rescue[] = { "sh", "[", "ls", NULL };
    const char *const *list;
    ++calls;
    if (!strcmp(path, "/tmp") || !strcmp(path, ".") || !strcmp(path, "../tmp") ||
        !strcmp(path, "tmp/")) list = tmp;
    else if (!strcmp(path, "/")) list = root;
    else if (!strcmp(path, "/rescue")) list = rescue;
    else return -M_ENOENT;
    if (!list[index]) return 0;
    strcpy(name, list[index]);
    return 1;
}

static void check(const char *pattern, const char *words, unsigned bytes) {
    char out[256];
    assert(bytes < sizeof out);
    memset(out, '!', sizeof out);
    int count = 0;
    for (unsigned i = 0; i < bytes; ++i) if (!words[i]) ++count;
    assert(sh_glob("/tmp", pattern, out, bytes) == count);
    assert(!memcmp(out, words, bytes));
    assert(out[bytes] == '!');
    memset(out, '!', sizeof out);
    assert(sh_glob("/tmp", pattern, out, bytes - 1) == -1);
    assert(out[bytes - 1] == '!');
}
#define EXPECT(pattern, packed) check(pattern, packed, sizeof(packed))

int main(void) {
    EXPECT("hello", "hello");
    EXPECT("", "");
    EXPECT("*/word", "*/word");
    assert(!calls);
    EXPECT("*", "a\0a.txt\0a1\0ab\0abcba\0b.txt\0ba\0c.txt\0z");
    EXPECT(".*", ".dot");
    EXPECT("[.]dot", "[.]dot");
    EXPECT("z*", "z");
    EXPECT("?.txt", "a.txt\0b.txt\0c.txt");
    EXPECT("[ac].txt", "a.txt\0c.txt");
    EXPECT("[a-b].txt", "a.txt\0b.txt");
    EXPECT("[!cb].txt", "a.txt");
    EXPECT("[^a-b].txt", "c.txt");
    EXPECT("[0-9].txt", "[0-9].txt");
    EXPECT("a[0-9]", "a1");
    EXPECT("*a*b*a", "abcba");
    EXPECT("**a**?*a", "abcba");
    EXPECT("a*?*z", "a*?*z");
    EXPECT("[", "[");
    EXPECT("[]", "[]");
    EXPECT("[!", "[!");
    EXPECT("[a-", "[a-");
    EXPECT("?", "a\0z");
    EXPECT("./?", "./a\0./z");
    EXPECT("../tmp/?", "../tmp/a\0../tmp/z");
    EXPECT("tmp//?", "tmp//a\0tmp//z");
    EXPECT("/tmp/?", "/tmp/a\0/tmp/z");
    EXPECT("/missing/*", "/missing/*");
    EXPECT("/*", "/bin\0/rescue\0/tmp");
    EXPECT("/rescue/[", "/rescue/[");
    EXPECT("/rescue/[[]", "/rescue/[");
    EXPECT("/rescue/*", "/rescue/[\0/rescue/ls\0/rescue/sh");
    EXPECT("/rescue/[ls]?", "/rescue/ls\0/rescue/sh");
    EXPECT("/tmp/*/", "/tmp/*/");
    EXPECT("*****?*?*?*?*?*?*?*?*?*?", "*****?*?*?*?*?*?*?*?*?*?");
    assert(sh_glob("/", "*", NULL, 0) == -1);
    puts("SwiftBSD-M native globbing, dot files, sort and bounds passed");
}
