#pragma once

// Called by the serial shell. Returns zero for unrelated commands.
int fs_command(const char *cmd, const char *args);

// Serialized /flash backend. Supply a bare filename. Each operation mounts
// a current directory and returns a nonnegative result or a negative M_E*.
// Successful reads verify the complete file checksum, even for a slice.
// Discard the destination on error. Writes return the input byte count.
int fs_size(const char *name);
int fs_read(const char *name, unsigned offset, unsigned char *dest, unsigned capacity);
int fs_write(const char *name, const unsigned char *data, unsigned size, int append);
int fs_remove(const char *name);
// Copy one occupied name into a 24-byte or larger buffer. Zero means end.
int fs_dir(unsigned index, char *name);
int fs_list(void);
