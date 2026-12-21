// Host tests for the exact Swift interpreter used by the Cortex-M4 target.
#include "pdp.h"
#include <assert.h>
#include <stdio.h>

static uint16_t text[32768], data[32768], r[34];
static unsigned fault;
enum { SP = 6, PC = 7, PS = 8, N = 8, Z = 4, V = 2, C = 1 };

unsigned pdp_faulted(void) { return fault; }

unsigned pdp_load(unsigned a, unsigned kind) {
    assert(a <= 65535 && kind <= 3);
    if (a & kind & 1) { fault = 1; return 0; }
    unsigned x = (kind & 2 ? text : data)[a / 2];
    return kind & 1 ? x : (x >> ((a & 1) * 8)) & 255;
}

void pdp_store(unsigned a, unsigned x, unsigned kind) {
    assert(a <= 65535 && kind <= 3 && x <= (kind & 1 ? 65535u : 255u));
    if ((a & kind & 1) || kind >= 2) { fault = 1; return; }
    if (kind == 1) data[a / 2] = x;
    else {
        unsigned sh = (a & 1) * 8;
        data[a / 2] = (data[a / 2] & ~(255u << sh)) | (x << sh);
    }
}

static void one(uint16_t instruction) {
    r[PC] = 0;
    text[0] = instruction;
    assert(pdp_run(r, 1) == 0);
}

// The 2.11BSD C runtime implements long division and remainder via FP11.
// Cross a scheduler boundary on every instruction so accumulators must
// survive a context switch. Guest 32-bit values are high word first.
static void check_long(int32_t dividend, int32_t divisor) {
    r[SP] = 2048;
    data[1025] = (uint32_t)dividend >> 16;
    data[1026] = (uint16_t)dividend;
    data[1027] = (uint32_t)divisor >> 16;
    data[1028] = (uint16_t)divisor;
    one(0170012); // SETL
    text[1] = 2;
    one(0177066); // LDCIF 2(sp),f0
    one(0174002); // STF f0,f2
    text[1] = 6;
    one(0177366); // LDCIF 6(sp),f3
    one(0174403); // DIVF f3,f0
    one(0175446); // STCFI f0,-(sp)
    assert(r[SP] == 2044);
    assert(((uint32_t)data[1022] << 16 | data[1023]) == (uint32_t)(dividend / divisor));
    text[1] = 0040200;
    one(0171427); // MODF #1,f0
    one(0171103); // MULF f3,f1
    one(0173201); // SUBF f1,f2
    one(0175646); // STCFI f2,-(sp)
    assert(r[SP] == 2040);
    assert(((uint32_t)data[1020] << 16 | data[1021]) == (uint32_t)(dividend % divisor));
    one(0170002); // SETI
}

int main(void) {
    // The displacement is fetched from I space. The final PC-relative
    // address uses D space, including the pointer for deferred modes.
    text[1] = 12;
    data[1] = 0xffff;
    data[6] = 0xdead;
    data[8] = 12;
    one(0012700); assert(r[0] == 12 && r[PC] == 4); // MOV #12,r0
    one(0013700); assert(r[0] == 0xdead);           // MOV @#12,r0
    one(0016700); assert(r[0] == 12);               // MOV 12(pc),r0
    one(0017700); assert(r[0] == 0xdead);           // MOV @12(pc),r0
    one(0113700); assert(r[0] == 0xffad);           // MOVB sign extends
    one(0105200); assert(r[0] == 0xffae);           // INCB preserves high byte
    r[SP] = 32;
    one(0110046); assert(r[SP] == 30 && data[15] == 0xae);
    r[1] = 30;
    one(0105221); assert(r[1] == 31 && data[15] == 0xaf); // RMW increments once

    r[SP] = 1024;
    text[1] = 8;
    text[6] = 0000207;
    one(0004767); // JSR PC,8(PC)
    assert(r[PC] == 12 && r[SP] == 1022 && data[511] == 4);
    assert(pdp_run(r, 1) == 0 && r[PC] == 4 && r[SP] == 1024);
    r[0] = 5;
    one(0077001); // SOB r0,.-0
    assert(pdp_run(r, 4) == 0 && r[PC] == 2 && !r[0]);

    for (int a = 0; a < 256; ++a) {
        for (int b = 0; b < 256; ++b) {
            r[0] = a;
            r[1] = b;
            one(0120001); // CMPB r0,r1 sets flags from r0 - r1
            int diff = (int8_t)a - (int8_t)b;
            int flags = ((a-b) & 128 ? N : 0) | (a == b ? Z : 0) |
                        (diff > 127 || diff < -128 ? V : 0) | (a < b ? C : 0);
            assert(r[PS] == flags && r[0] == a && r[1] == b);
        }
    }
    r[0] = 0x7fff; r[1] = 1;
    one(0060100); assert(r[0] == 0x8000 && r[PS] == (N|V)); // ADD
    one(0160100); assert(r[0] == 0x7fff && r[PS] == V);     // SUB
    r[0] = 0xfffe; r[2] = 3;
    one(0070002); assert(r[0] == 65535 && r[1] == 65530 && r[PS] == N);
    one(0071002); assert(r[0] == 65534 && !r[1] && r[PS] == N);
    r[0] = 0x8000; r[2] = 65535;
    one(0071002); assert(r[PS] & V); // INT32_MIN / -1
    r[2] = 0;
    one(0071002); assert((r[PS] & (V|C)) == (V|C)); // division by zero
    r[2] = 32;
    one(0073002); assert(r[0] == 65535 && r[1] == 65535 && r[PS] == (N|C));

    check_long(37, 8);
    check_long(-123456789, 13);
    check_long(123456789, -13);
    check_long(INT32_MIN, 7);
    check_long(INT32_MAX, INT32_MIN);
    check_long(0, -1);
    text[0] = 0170011; // SETD in 2.11BSD startup
    text[1] = 0104404; // TRAP 4
    r[PC] = 0;
    assert(pdp_run(r, 0) == 0 && !r[PC]);
    assert(pdp_run(r, 50) == 0x10004 && r[PC] == 4);
    text[2] = 0;
    assert(pdp_run(r, 1) == 0x20000); // privileged HALT
    r[PC] = 1;
    assert(pdp_run(r, 1) == 0x30000);
    puts("SwiftBSD-M PDP-11 split I/D, byte operands, calls, flags, EIS, FP11 long arithmetic and traps passed");
}
