// Stages share flash but have private state. Stacks borrow the
// idle upload buffer. Data windows occupy GUEST instead of PDP-11 pages.
#pragma once
#include "native_parse.h"
#define N_ROM 0x40000u
#define N_ENTRY (N_ROM + 256u)
#define N_DATA(i) (0x20038000u + (i) * 4096u)
// Slot three runs sh on a larger stack for scripts and parser state.
#define N_SH 3u
#define N_STACK(i) ((i) == N_SH ? 0x2003c000u : 0x20008000u + (i) * 8192u)
#define N_BYTES(i) ((i) == N_SH ? 16384u : 8192u)
#define N_LOW(i) (N_STACK(i) + N_BYTES(i)/8u)
#define N_TOP(i) (N_STACK(i) + N_BYTES(i))
#define N_START 640u
extern const unsigned char native_file_size[]; // absolute linker symbol
const char *native_name(unsigned i);
int native_command(const unsigned char *bytes, unsigned length);
void native_svc(unsigned i, unsigned *frame);
void native_stopped(unsigned i, unsigned reason, int result);
void native_resume(unsigned pid);
unsigned native_current(void);
void user_map(unsigned slot);
void native_prepare(unsigned i, unsigned *frame);
