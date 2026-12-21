#pragma once

// Expand a token with an unquoted final-component pattern. The shell's cwd
// must agree with its process cwd. Write sorted NUL-separated words, each
// including the original directory prefix. Unmatched patterns stay literal.
// Return the number of words, or -1 if the result does not fit. On error
// discard the output. The output buffer must be separate from both inputs.
int sh_glob(const char *cwd, const char *pattern, char *out, unsigned size);
