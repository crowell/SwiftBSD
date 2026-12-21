#pragma once
#include <stdint.h>
unsigned pdp_load(unsigned address, unsigned kind);
void pdp_store(unsigned address, unsigned value, unsigned kind);
unsigned pdp_faulted(void);
unsigned pdp_run(uint16_t *regs, unsigned budget);
void pdp_startup(void);
int pdp_command(const char *cmd, const char *args);

struct pdp_image {
    const char *name;
    const unsigned char *file;
    unsigned size;
};
extern const struct pdp_image pdp_images[];
