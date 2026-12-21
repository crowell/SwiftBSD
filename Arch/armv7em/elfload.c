// SwiftBSD-M accepts the two-segment executable layout from user.ld.
// Decode bytes individually because an uploaded image may be unaligned.
#include "elfload.h"
#include "mabi.h"

enum {
    EH_SIZE = 52, PH_SIZE = 32, SH_SIZE = 40,
    ET_EXEC = 2, EM_ARM = 40, PT_LOAD = 1, RX = 5, RW = 6,
    EABI5 = 0x05000000, SOFT_FLOAT = 0x200
};

static unsigned u16(const unsigned char *p) {
    return p[0] | (unsigned)p[1] << 8;
}

static unsigned u32(const unsigned char *p) {
    return u16(p) | u16(p + 2) << 16;
}

struct segment { unsigned offset, bytes; };

static int segment(const unsigned char *ph, unsigned base, unsigned capacity,
                   unsigned flags, unsigned first, unsigned size, struct segment *s) {
    unsigned memory = u32(ph + 20), align = u32(ph + 28);
    s->offset = u32(ph + 4);
    s->bytes = u32(ph + 16);
    if (u32(ph) != PT_LOAD || u32(ph + 8) != base || u32(ph + 12) != base ||
        u32(ph + 24) != flags || !memory || memory > capacity || s->bytes > memory ||
        s->offset < first || s->offset > size || s->bytes > size - s->offset)
        return 0;
    // ELF permits either 0 or 1 for no alignment requirement.
    if (align > 1 && ((align & (align - 1)) || ((base ^ s->offset) & (align - 1))))
        return 0;
    return 1;
}

static void install(const unsigned char *file, const struct segment *s,
                    unsigned char *dst, unsigned capacity) {
    unsigned i = 0;
    for (; i < s->bytes; ++i) dst[i] = file[s->offset + i];
    // Zero BSS and all remaining accessible bytes from the previous task.
    for (; i < capacity; ++i) dst[i] = 0;
}

int elf_load(const unsigned char *file, unsigned size, unsigned char *code,
             unsigned char *data, unsigned *entry) {
    // LLD may emit either the System V (0) or GNU (3) OSABI tag for our ELF.
    if (!file || !code || !data || !entry || size < EH_SIZE ||
        u32(file) != 0x464c457f || file[4] != 1 || file[5] != 1 || file[6] != 1 ||
        (file[7] && file[7] != 3) || file[8] ||
        u16(file + 16) != ET_EXEC || u16(file + 18) != EM_ARM ||
        u32(file + 20) != 1 || (u32(file + 36) & ~SOFT_FLOAT) != EABI5 ||
        u16(file + 40) != EH_SIZE || u16(file + 42) != PH_SIZE || u16(file + 44) != 2)
        return -M_ENOEXEC;

    unsigned ph = u32(file + 28);
    if (ph < EH_SIZE || (ph & 3) || ph > size || 2 * PH_SIZE > size - ph)
        return -M_ENOEXEC;

    // Both program headers and both file ranges must fit in order. No dynamic
    // linker, relocation processing or writable code is supported.
    struct segment text, rw;
    if (!segment(file + ph, ELF_CODE_BASE, ELF_CODE_SIZE, RX, ph + 2 * PH_SIZE, size, &text) ||
        !segment(file + ph + PH_SIZE, ELF_DATA_BASE, ELF_DATA_SIZE, RW,
                 text.offset + text.bytes, size, &rw))
        return -M_ENOEXEC;

    // The linker may omit the section table. Reject a truncated advertised
    // table even though section contents are unnecessary for execution.
    unsigned sh = u32(file + 32), count = u16(file + 48), names = u16(file + 50);
    if (count) {
        if (u16(file + 46) != SH_SIZE || names >= count || (sh & 3) ||
            sh < rw.offset + rw.bytes || sh > size || count * SH_SIZE > size - sh)
            return -M_ENOEXEC;
    } else if (sh || names) {
        return -M_ENOEXEC;
    }

    unsigned thumb = u32(file + 24), pc = thumb & ~1u;
    if (!(thumb & 1) || pc < ELF_CODE_BASE || text.bytes < 2 ||
        pc - ELF_CODE_BASE > text.bytes - 2)
        return -M_ENOEXEC;

    install(file, &text, code, ELF_CODE_SIZE);
    install(file, &rw, data, ELF_DATA_SIZE);
    *entry = thumb;
    return 0;
}
