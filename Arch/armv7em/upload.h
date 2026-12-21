#pragma once

// Scratch shared by the shell's ELF loader and the transfer in progress.
#define UPLOAD_LIMIT 24576u
extern unsigned char image_buffer[UPLOAD_LIMIT];

int upload_command(const char *cmd, const char *args);
int upload_active(void);
void upload_cancel(void);
