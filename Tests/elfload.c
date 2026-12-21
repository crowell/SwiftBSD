// Host tests for fixed-address ELF32 user programs. Pass built .elf files to
// verify that the exact images linked by the Swift SDK satisfy this ABI.
#include "elfload.h"
#include "mabi.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

enum { TEXT = 52, DATA = TEXT + 32, RX_OFF = 128, RW_OFF = 144, SIZE = RW_OFF + 4 };
static unsigned char storage[65536 + 1], code[ELF_CODE_SIZE], data[ELF_DATA_SIZE];
static unsigned char *const file = storage + 1;  // deliberately unaligned
static unsigned entry;

static void put(unsigned pos, unsigned value) {
    for (unsigned i = 0; i < 4; ++i) file[pos + i] = value >> (i * 8);
}

static unsigned get(unsigned pos) {
    unsigned value = 0;
    for (unsigned i = 0; i < 4; ++i) value |= (unsigned)file[pos + i] << (i * 8);
    return value;
}

static void header(unsigned ph, unsigned offset, unsigned address, unsigned flags) {
    put(ph, 1); // PT_LOAD
    put(ph + 4, offset);
    put(ph + 8, address);
    put(ph + 12, address);
    put(ph + 16, 4);
    put(ph + 20, 16); // twelve additional bytes of zero-filled memory
    put(ph + 24, flags);
    put(ph + 28, 16);
}

static void fixture(void) {
    memset(file, 0, SIZE);
    memcpy(file, "\177ELF\1\1\1", 7);
    put(16, 2 | (40u << 16)); // ET_EXEC, EM_ARM
    put(20, 1);
    put(24, ELF_CODE_BASE + 3);
    put(28, TEXT);
    put(36, 0x05000200);
    put(40, 52 | (32u << 16));
    put(44, 2);
    header(TEXT, RX_OFF, ELF_CODE_BASE, 5);
    header(DATA, RW_OFF, ELF_DATA_BASE, 6);
    put(RX_OFF, 0x4770bf00);
    put(RW_OFF, 0xdecafbad);
}

static void check_region(unsigned ph, unsigned char *output, unsigned capacity) {
    unsigned offset = get(ph + 4), bytes = get(ph + 16);
    assert(!memcmp(output, file + offset, bytes));
    for (unsigned i = bytes; i < capacity; ++i) assert(!output[i]);
}

static void valid(unsigned size) {
    memset(code, 0xa5, sizeof code);
    memset(data, 0xa5, sizeof data);
    assert(!elf_load(file, size, code, data, &entry));
    assert(entry == get(24));
    check_region(get(28), code, sizeof code);
    check_region(get(28) + 32, data, sizeof data);
}

static void rejected(unsigned size) {
    memset(code, 0xa5, sizeof code);
    memset(data, 0xa5, sizeof data);
    entry = 9;
    assert(elf_load(file, size, code, data, &entry) == -M_ENOEXEC);
    assert(entry == 9);
    for (unsigned i = 0; i < sizeof code; ++i) assert(code[i] == 0xa5);
    for (unsigned i = 0; i < sizeof data; ++i) assert(data[i] == 0xa5);
}

static void bad_inputs(void) {
    for (unsigned n = 0; n < SIZE; ++n) rejected(n);
    static const struct { unsigned pos, value; } cases[] = {
        {0, 0}, {4, 0x10102}, {5, 2}, {6, 0}, {7, 9}, {8, 1},
        {16, 3 | (40u << 16)}, {18, 183 | (1u << 16)}, {20, 0},
        {24, ELF_CODE_BASE}, {24, ELF_CODE_BASE - 1}, {24, ELF_CODE_BASE + 5},
        {24, ELF_DATA_BASE + 1}, {24, ~0u},
        {28, 12}, {28, TEXT + 1}, {28, ~3u}, {32, RW_OFF},
        {36, 0x04000200}, {36, 0x05000400}, {36, 0x05000600},
        {40, 48 | (32u << 16)}, {42, 24 | (2u << 16)}, {44, 1}, {44, 3},
        {TEXT, 2}, {TEXT + 4, 0}, {TEXT + 8, ELF_DATA_BASE}, {TEXT + 16, 3},
        {TEXT + 20, ELF_CODE_SIZE + 1}, {TEXT + 24, 7}, {TEXT + 28, 3},
        {DATA, 3}, {DATA + 4, RX_OFF}, {DATA + 4, ~15u}, {DATA + 8, ELF_CODE_BASE},
        {DATA + 12, 0}, {DATA + 16, ~0u}, {DATA + 20, 1},
        {DATA + 20, ELF_DATA_SIZE + 1}, {DATA + 24, 7}, {DATA + 28, 32}
    };
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; ++i) {
        unsigned pos = cases[i].pos, original = get(pos);
        put(pos, cases[i].value);
        rejected(SIZE);
        put(pos, original);
    }
}

int main(int argc, char **argv) {
    fixture();
    valid(SIZE);
    bad_inputs();

    put(36, 0x05000000); // unspecified calling convention defaults to base AAPCS
    put(TEXT + 28, 0);
    put(DATA + 28, 1);
    put(DATA + 16, 0); // pure BSS
    valid(RW_OFF);

    fixture();
    put(TEXT + 16, ELF_CODE_SIZE);
    put(TEXT + 20, ELF_CODE_SIZE);
    put(DATA + 4, RX_OFF + ELF_CODE_SIZE);
    put(DATA + 16, ELF_DATA_SIZE);
    put(DATA + 20, ELF_DATA_SIZE);
    valid(RX_OFF + ELF_CODE_SIZE + ELF_DATA_SIZE);

    for (int i = 1; i < argc; ++i) {
        FILE *in = fopen(argv[i], "rb");
        assert(in);
        size_t n = fread(file, 1, sizeof storage - 1, in);
        assert(n && feof(in) && !ferror(in));
        fclose(in);
        valid((unsigned)n);
        if (get(32)) rejected(get(32)); // advertised section table missing
    }
    puts("SwiftBSD-M ELF32 segments, Thumb entry, ABI, truncation and zero-fill passed");
}
