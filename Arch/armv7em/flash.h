#pragma once
#include <stdint.h>

// External NOR. All operations return 1 on success and 0 on failure.
enum { FLASH_BYTES = 2097152, FLASH_SECTOR = 4096, FLASH_PAGE = 256 };

int flash_init(void);
unsigned flash_id(void);
int flash_read(unsigned offset, void *dst, unsigned len);
int flash_program(unsigned offset, const void *src, unsigned len);
int flash_erase(unsigned offset);
