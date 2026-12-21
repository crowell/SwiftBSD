#pragma once

// The application linker script and MPU mappings use these two SRAM windows.
#define ELF_CODE_BASE 0x20020000u
#define ELF_CODE_SIZE (32u * 1024)
#define ELF_DATA_BASE 0x20028000u
#define ELF_DATA_SIZE (16u * 1024)

// The caller provides disjoint code and data windows of the sizes above,
// a separate immutable input buffer and an entry output. Returns 0 and the
// odd Thumb entry address, or -M_ENOEXEC with every output untouched.
int elf_load(const unsigned char *file, unsigned size, unsigned char *code,
             unsigned char *data, unsigned *entry);
