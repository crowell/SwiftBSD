// Recursive descent over an immutable script. Validate once without any
// expansion or side effects, then walk the same text to execute. Loop bodies
// rewind the cursor instead of building a tree or recursing per iteration.
#include "sh_list.h"

enum { SYNTAX = -1, LIMIT = -2, MORE = 1, STOP = 2 };
enum { MAX_DEPTH = 4, MAX_STAGES = 3, MAX_ARGS = 16 };
enum token {
    END, NL, SEMI, AND, OR, PIPE, INPUT, OUTPUT,
    WORD, NOT, IF, FOR, WHILE, UNTIL, IN, THEN, ELIF, ELSE, FI, DO, DONE
};
struct cursor {
    const char *start, *end;
    enum token token;
    unsigned used; // live for-loop words in sh_workspace
};

#define TRY(expr) do { int rc_ = (expr); if (rc_) return rc_; } while (0)

static int blank(char c) { return c == ' ' || c == '\t' || c == '\r'; }
static int separator(char c) {
    return blank(c) || c == '\n' || c == ';' || c == '|' || c == '&' || c == '<' || c == '>';
}

// Skip one word. A command substitution has its own quote context, so
// delimiters inside it must not terminate the surrounding pipeline.
static int word_end(const char **end, unsigned depth) {
    const char *s = *end;
    char quote = 0;
    while (*s) {
        char c = *s;
        if (c == '\\' && quote != '\'') {
            if (!s[1] || (s[1] == '\n' && !s[2])) return MORE;
            s += 2;
        } else if (c == '$' && s[1] == '(' && quote != '\'') {
            if (depth == MAX_DEPTH) return LIMIT;
            s += 2;
            TRY(word_end(&s, depth + 1));
        } else if (quote) {
            if (c == quote) quote = 0;
            ++s;
        } else if (c == '\'' || c == '"') {
            quote = *s++;
        } else if (c == '(' || c == ')') {
            if (!depth) return SYNTAX;
            ++s;
            if (c == ')') { *end = s; return 0; }
            if (depth == MAX_DEPTH) return LIMIT;
            TRY(word_end(&s, depth + 1));
        } else if (!depth && separator(c)) {
            break;
        } else {
            ++s;
        }
    }
    if (quote || depth) return MORE;
    *end = s;
    return 0;
}

static enum token keyword(const char *s, const char *end) {
    static const char *const keywords[] = {
        "!", "if", "for", "while", "until", "in", "then", "elif", "else", "fi", "do", "done"
    };
    for (unsigned i = 0; i < sizeof keywords / sizeof *keywords; ++i) {
        const char *k = keywords[i], *p = s;
        while (p < end && *k && *p == *k) { ++p; ++k; }
        if (p == end && !*k) return (enum token)(NOT + i);
    }
    return WORD;
}

static int next(struct cursor *p) {
    const char *s = p->end;
    for (;;) {
        while (blank(*s)) ++s;
        if (*s != '\\' || s[1] != '\n') break;
        s += 2;
        if (!*s) return MORE;
    }
    if (*s == '#') while (*s && *s != '\n') ++s;
    p->start = s;
    switch (*s) {
    case 0: p->token = END; p->end = s; return 0;
    case '\n': p->token = NL; break;
    case ';': p->token = SEMI; break;
    case '<': p->token = INPUT; break;
    case '>': p->token = OUTPUT; if (s[1] == '>') ++s; break;
    case '&':
        if (s[1] != '&') return SYNTAX;
        ++s;
        p->token = AND;
        break;
    case '|':
        if (s[1] == '|') { ++s; p->token = OR; }
        else p->token = PIPE;
        break;
    default:
        TRY(word_end(&s, 0));
        p->token = keyword(p->start, s);
        p->end = s;
        return 0;
    }
    p->end = s + 1;
    return 0;
}

static int blank_lines(struct cursor *p) {
    while (p->token == NL) TRY(next(p));
    return 0;
}

static int expected(struct cursor *p) { return p->token == END ? MORE : SYNTAX; }

// Commands, pipes and redirects are passed intact to the expansion layer.
// Check their structure even in skipped branches and short-circuited lists.
static int pipeline(struct cursor *p, int run) {
    const char *start = p->start, *end = start;
    unsigned stage = 0, input = 0, output = 0;
    for (;;) {
        unsigned argc = 0;
        while (p->token >= WORD || p->token == INPUT || p->token == OUTPUT) {
            if (p->token == INPUT || p->token == OUTPUT) {
                if (p->token == INPUT) {
                    if (stage || input) return SYNTAX;
                    input = 1;
                } else {
                    if (output) return SYNTAX;
                    output = 1;
                }
                TRY(next(p));
                if (p->token < WORD) return expected(p);
            } else {
                if (!argc && p->token != WORD && p->token != IN) return SYNTAX;
                if (++argc > MAX_ARGS) return LIMIT;
            }
            end = p->end;
            TRY(next(p));
        }
        if (!argc) return expected(p);
        if (p->token != PIPE) break;
        if (output) return SYNTAX;
        if (++stage >= MAX_STAGES) return LIMIT;
        TRY(next(p));
        TRY(blank_lines(p));
    }
    if (run) sh_set_status(sh_command(start, (unsigned)(end - start)));
    return 0;
}

static int list(struct cursor *p, unsigned depth, int run);

static int conditional(struct cursor *p, unsigned depth, int run) {
    int pending = run;
    do {
        TRY(next(p)); // if or elif
        TRY(list(p, depth, pending));
        if (p->token != THEN) return expected(p);
        int selected = pending && !sh_status();
        TRY(next(p));
        TRY(list(p, depth, selected));
        if (selected) pending = 0;
    } while (p->token == ELIF);
    if (p->token == ELSE) {
        TRY(next(p));
        TRY(list(p, depth, pending));
    } else if (pending) {
        sh_set_status(0); // No branch selected.
    }
    if (p->token != FI) return expected(p);
    return next(p);
}

static int repeat(struct cursor *p, unsigned depth, int run) {
    int until = p->token == UNTIL, status = 0;
    const char *condition = p->end;
    for (;;) {
        if (run && sh_stop()) return STOP;
        p->end = condition;
        TRY(next(p));
        TRY(list(p, depth, run));
        if (p->token != DO) return expected(p);
        int selected = run && ((sh_status() != 0) == until);
        TRY(next(p));
        TRY(list(p, depth, selected));
        if (p->token != DONE) return expected(p);
        if (!selected) break;
        status = sh_status();
    }
    if (run) sh_set_status(status);
    return next(p);
}

static int identifier(const char *s, const char *end) {
    for (const char *c = s; c < end; ++c) {
        if ((*c >= 'a' && *c <= 'z') || (*c >= 'A' && *c <= 'Z') || *c == '_') continue;
        if (c == s || *c < '0' || *c > '9') return 0;
    }
    return s != end;
}

static int for_list(struct cursor *p, unsigned depth, int run) {
    TRY(next(p));
    const char *name = p->start;
    unsigned n = (unsigned)(p->end - name);
    if (!identifier(name, p->end)) return expected(p);
    TRY(next(p));
    TRY(blank_lines(p));
    if (p->token != IN) return expected(p);
    TRY(next(p));
    const char *raw = p->start, *end = raw;
    while (p->token >= WORD) {
        end = p->end;
        TRY(next(p));
    }
    if (p->token != SEMI && p->token != NL) return expected(p);
    TRY(next(p));
    TRY(blank_lines(p));
    if (p->token != DO) return expected(p);
    const char *body = p->end;
    unsigned saved = p->used;
    char *words = (char *)sh_workspace;
    int count = 0;
    if (run && raw != end) {
        count = sh_words(raw, (unsigned)(end - raw), words + saved, sizeof sh_workspace - saved);
        if (count < 0) return LIMIT;
        // Reserve only the expanded words, leaving space for nested loops.
        for (int i = 0; i < count; ++i) {
            while (p->used < sizeof sh_workspace && words[p->used]) ++p->used;
            if (p->used == sizeof sh_workspace) return LIMIT;
            ++p->used;
        }
    }
    unsigned value = saved;
    do {
        if (run && sh_stop()) return STOP;
        if (count) {
            if (sh_assign(name, n, words + value)) return LIMIT;
            while (words[value++]) {}
        }
        p->end = body;
        TRY(next(p));
        TRY(list(p, depth, count > 0));
        if (p->token != DONE) return expected(p);
    } while (--count > 0);
    if (run && value == saved) sh_set_status(0);
    p->used = saved;
    return next(p);
}

// && and || have equal precedence and associate left to right.
static int list(struct cursor *p, unsigned depth, int run) {
    TRY(blank_lines(p));
    if (!depth && p->token == END) return 0;
    for (;;) {
        int selected = run;
        for (;;) {
            if (run && sh_stop()) return STOP;
            int invert = p->token == NOT;
            if (invert) { TRY(next(p)); TRY(blank_lines(p)); }
            if (p->token >= IF && p->token <= UNTIL && depth == MAX_DEPTH) return LIMIT;
            switch (p->token) {
            case IF: TRY(conditional(p, depth + 1, selected)); break;
            case WHILE: case UNTIL: TRY(repeat(p, depth + 1, selected)); break;
            case FOR: TRY(for_list(p, depth + 1, selected)); break;
            case WORD: case IN: case INPUT: case OUTPUT: TRY(pipeline(p, selected)); break;
            default: return expected(p);
            }
            if (run && sh_stop()) return STOP;
            if (selected && invert) sh_set_status(!sh_status());
            if (p->token != AND && p->token != OR) break;
            selected = run && ((p->token == AND) == (sh_status() == 0));
            TRY(next(p));
            TRY(blank_lines(p));
        }
        if (p->token == END) return 0;
        if (p->token != SEMI && p->token != NL) return SYNTAX;
        TRY(next(p));
        TRY(blank_lines(p));
        if (p->token == END || p->token >= THEN) return 0;
    }
}

static int walk(const char *script, int run) {
    struct cursor p = { .end = script };
    TRY(next(&p));
    TRY(list(&p, 0, run));
    return p.token == END ? 0 : SYNTAX;
}

int sh_list(const char *script, int execute) {
    if (!script) return SYNTAX;
    int rc = walk(script, 0);
    if (!rc && execute) rc = walk(script, 1);
    return rc == STOP ? 0 : rc;
}
