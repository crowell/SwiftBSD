// Native commands share the serial shell's 96-byte input limit.
#pragma once
#define N_STAGES 3
#define N_ARGS 16
#define N_LINE 96

struct native_stage {
    unsigned argc;
    char *argv[N_ARGS + 1];
};

struct native_plan {
    struct native_stage stage[N_STAGES];
    unsigned count;
    char *input, *output;
    int append;
    char storage[N_LINE + 1];
};

// Parse one NUL-terminated line. All string pointers refer to plan->storage.
// Use the plan in place and only on success. Syntax errors return -1 and
// command size, argument or stage limits return -2.
int native_parse(const char *line, struct native_plan *plan);
