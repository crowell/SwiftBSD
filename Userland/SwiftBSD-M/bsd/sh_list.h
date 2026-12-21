// Control flow for the native SwiftBSD-M shell. Scripts must stay valid
// until sh_list returns. Callback input spans need not be NUL-terminated.
#pragma once

// Validate the entire script before running any commands. The return value
// is 0 on completion, 1 for more input, -1 for syntax and -2 for limits.
// Command status is separate and available through sh_status().
int sh_list(const char *script, int execute);

extern unsigned char sh_workspace[1536];
int sh_command(const char *start, unsigned len);
int sh_assign(const char *name, unsigned n, const char *value);
int sh_words(const char *raw, unsigned n, char *out, unsigned capacity);
int sh_stop(void);
int sh_status(void);
void sh_set_status(int status);
