#pragma once

// Called by the privileged console thread. Paths must be NUL terminated.
// One user process owns descriptors 3 through 7. Only /tmp and device
// nodes accept user writes. All operations return a negative M_E* on error.
// Zero-based live directory enumeration. Return 1 and a leaf in name
// (M_PATH_MAX + 1 bytes), 0 at end, or a negative error. No sensor sampling.
int vfs_dir(const char *path, unsigned index, char *name);
int vfs_open(const char *path, unsigned flags);
int vfs_read(unsigned fd, unsigned char *dest, unsigned count);
int vfs_write(unsigned fd, const unsigned char *src, unsigned count);
int vfs_close(unsigned fd);
void vfs_close_all(void);
// Guest kernel only. The guest checks creation and access modes, and the VFS
// confines random access and anonymous open files to /tmp.
int vfs_open_tmp(const char *path, int truncate);
int vfs_seek_tmp(unsigned fd, unsigned pos);
int vfs_size_tmp(unsigned fd);
int vfs_remove_tmp(const char *path);

// Console-only binary transfer and loading under /bin or /flash.
// Install returns 0. Fetch returns the complete file size, never a prefix.
int vfs_installable(const char *path);
int vfs_install(const char *path, const unsigned char *data, unsigned size);
int vfs_fetch(const char *path, unsigned char *dest, unsigned capacity);

// Handle commands with absolute paths, preserving the bare flash commands.
int vfs_command(const char *cmd, const char *args);

struct m_file;
void vfs_snapshot(struct m_file *out);
