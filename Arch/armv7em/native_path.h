#pragma once

// Resolve a NUL-terminated shell pathname against a canonical cwd.
// dest is a separate M_PATH_MAX + 1 byte buffer, valid only on success.
// This is lexical normalization. The VFS checks existence and permissions.
int native_path(const char *cwd, const char *path, char *dest);
