// Split a native pipeline without allocating memory or performing expansion.
#include "native_parse.h"

static int space(char c) { return c == ' ' || c == '\t'; }

static int delimiter(char c) {
    return !c || space(c) || c == '|' || c == '<' || c == '>' || c == '&' || c == ';';
}

// Each word except the last consumes at least one separator. Removing
// quotes and escapes never expands a word, so N_LINE+1 includes every NUL.
static char *word(const char **line, char **out) {
    const char *p = *line;
    if (delimiter(*p)) return 0;
    char *start = *out;
    char quote = 0;
    while (*p && (quote || !delimiter(*p))) {
        char c = *p++;
        if (!quote && (c == '\'' || c == '"')) {
            quote = c;
        } else if (c == quote) {
            quote = 0;
        } else {
            if (c == '\\' && quote != '\'') {
                if (!*p) return 0;
                // In double quotes preserve backslashes before ordinary bytes.
                if (!quote || *p == '"' || *p == '\\' || *p == '$' || *p == '`') c = *p++;
            }
            *(*out)++ = c;
        }
    }
    if (quote) return 0;
    *(*out)++ = 0;
    *line = p;
    return start;
}

int native_parse(const char *line, struct native_plan *plan) {
    if (!line || !plan) return -1;
    for (unsigned i = 0; line[i]; ++i) {
        if (i == N_LINE) return -2;
        if (line[i] != '\t' && (line[i] < ' ' || line[i] > '~')) return -1;
    }
    *plan = (struct native_plan){0};
    plan->count = 1;
    struct native_stage *stage = plan->stage;
    char *out = plan->storage;
    for (;;) {
        while (space(*line)) ++line;
        if (!*line) return stage->argc ? 0 : -1;
        if (*line == '|') {
            if (!stage->argc || plan->output || line[1] == '|') return -1;
            if (plan->count == N_STAGES) return -2;
            stage = &plan->stage[plan->count++];
            ++line;
        } else if (*line == '<' || *line == '>') {
            int input = *line++ == '<';
            char **target = input ? &plan->input : &plan->output;
            if (*target || (input && plan->count != 1)) return -1;
            if (!input && *line == '>') {
                plan->append = 1;
                ++line;
            }
            while (space(*line)) ++line;
            *target = word(&line, &out);
            if (!*target || !**target) return -1;
        } else {
            char *arg = word(&line, &out);
            if (!arg || (!stage->argc && !*arg)) return -1;
            if (stage->argc == N_ARGS) return -2;
            stage->argv[stage->argc++] = arg;
        }
    }
}
