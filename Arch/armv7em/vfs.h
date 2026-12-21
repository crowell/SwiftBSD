#pragma once

// Called by the privileged console thread. Paths must be NUL terminated.
// One user process owns descriptors 3 through 7. Only /tmp and device
// nodes accept user writes. All operations return a negative M_E* on error.
int vfs_open(const char *path, unsigned flags);
int vfs_read(unsigned fd, unsigned char *dest, unsigned count);
int vfs_write(unsigned fd, const unsigned char *src, unsigned count);
int vfs_close(unsigned fd);
void vfs_close_all(void);

// Console-only binary transfer and loading under /bin or /flash.
// Install returns 0. Fetch returns the complete file size, never a prefix.
int vfs_installable(const char *path);
int vfs_install(const char *path, const unsigned char *data, unsigned size);
int vfs_fetch(const char *path, unsigned char *dest, unsigned capacity);

// Handle commands with absolute paths, preserving the bare flash commands.
int vfs_command(const char *cmd, const char *args);

struct m_file;
void vfs_snapshot(struct m_file *out);
