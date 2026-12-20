// Host NOR fixture. Tear each program or erase in turn, then remount from raw bytes.
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "flash.h"
#include "flashfs.h"

static unsigned char chip[FLASH_BYTES], saved[FLASH_BYTES];
static char output[16384];
static unsigned length, changes, interrupt_at;
static int read_error;

void uart_write(unsigned char byte) {
    assert(length + 1 < sizeof output);
    output[length++] = byte;
    output[length] = 0;
}

int flash_init(void) { return 1; }
unsigned flash_id(void) { return 0x856015; }

int flash_read(unsigned address, void *buf, unsigned n) {
    assert(address < FLASH_BYTES && n <= FLASH_BYTES - address);
    if (read_error) return 0;
    memcpy(buf, chip + address, n);
    return 1;
}

int flash_program(unsigned address, const void *src, unsigned n) {
    assert(address < FLASH_BYTES && n && n <= FLASH_PAGE - address % FLASH_PAGE);
    int torn = ++changes == interrupt_at;
    const unsigned char *bytes = src;
    for (unsigned i = 0; i < (torn ? n / 2 : n); ++i) {
        assert(chip[address+i] == 0xff);
        chip[address+i] = bytes[i];
    }
    return !torn;
}

int flash_erase(unsigned address) {
    assert(address < FLASH_BYTES && address % FLASH_SECTOR == 0);
    int torn = ++changes == interrupt_at;
    memset(chip + address, 0xff, torn ? FLASH_SECTOR / 2 : FLASH_SECTOR);
    return !torn;
}

static const char *run(const char *command, const char *args) {
    length = 0;
    output[0] = 0;
    assert(fs_command(command, args));
    return output;
}

static void expect(const char *command, const char *args, const char *wanted) {
    if (strcmp(run(command, args), wanted)) {
        fprintf(stderr, "%s %.40s expected [%s], got [%s]\n", command, args, wanted, output);
        assert(0);
    }
}

static void power_loss(const char *cmd, const char *args, const char *expected) {
    memcpy(saved, chip, sizeof chip);
    changes = 0;
    expect(cmd, args, expected);
    unsigned count = changes;
    assert(count > 1);
    for (interrupt_at = 1; interrupt_at <= count; ++interrupt_at) {
        memcpy(chip, saved, sizeof chip);
        changes = 0;
        expect(cmd, args, "fs: I/O error\n");
        expect("cat", "note", "hello!\n");
    }
    interrupt_at = 0;
    memcpy(chip, saved, sizeof chip);
}

int main(void) {
    memset(chip, 0xa5, sizeof chip);
    assert(!fs_command("uname", ""));
    expect("fs", "id", "flash: JEDEC 856015\n");
    expect("fs", "status", "fs: unformatted or corrupt (fs format CONFIRM)\n");
    expect("write", "note hello", "fs: unformatted or corrupt (fs format CONFIRM)\n");
    assert(strstr(run("fs", "format"), "usage:"));
    assert(!changes);
    expect("fs", "format CONFIRM", "fs: formatted\n");
    expect("fs", "status", "fs: mounted\n");
    expect("df", "", "0 bytes, 510/510 sectors free, 0/64 files\n");
    assert(strstr(run("write", "../test hi"), "expected"));
    assert(strstr(run("write", "123456789012345678901234 hi"), "expected"));
    expect("write", "note hello", "note: 5 bytes\n");
    expect("append", "note !", "note: 6 bytes\n");
    expect("ls", "", "note 6\n");
    expect("cat", "note", "hello!\n");
    read_error = 1;
    expect("write", "note changed", "fs: I/O error\n");
    read_error = 0;
    expect("cat", "note", "hello!\n");
    power_loss("append", "note xyz", "note: 9 bytes\n");
    power_loss("write", "note yes", "note: 3 bytes\n");
    power_loss("rm", "note", "removed\n");
    power_loss("fs", "format CONFIRM", "fs: formatted\n");
    expect("rm", "note", "removed\n");
    expect("cat", "note", "fs: not found\n");
    expect("append", "a", "a: 0 bytes\n");
    expect("cat", "a", "\n");
    char args[2 * FLASH_SECTOR + 8] = "a ";
    memset(args + 2, 'x', FLASH_SECTOR - 1);
    expect("write", args, "a: 4095 bytes\n");
    expect("append", "a yz", "a: 4097 bytes\n");
    expect("df", "", "4097 bytes, 508/510 sectors free, 1/64 files\n");
    run("cat", "a");
    assert(!strncmp(output, args + 2, FLASH_SECTOR - 1));
    assert(!strcmp(output + FLASH_SECTOR - 1, "yz\n"));
    memset(args + 2, 'x', 2 * FLASH_SECTOR);
    expect("write", args, "a: 8192 bytes\n");
    expect("append", "a p", "a: 8193 bytes\n");
    expect("df", "", "8193 bytes, 507/510 sectors free, 1/64 files\n");
    expect("write", "a", "a: 0 bytes\n");
    expect("df", "", "0 bytes, 510/510 sectors free, 1/64 files\n");
    for (unsigned i = 1; i < 64; ++i) {
        snprintf(args, sizeof args, "f%u test", i);
        assert(strstr(run("write", args), "4 bytes"));
    }
    expect("write", "extra test", "fs: directory full\n");
    expect("fs", "format CONFIRM", "fs: formatted\n");
    expect("ls", "", "(empty)\n");
    expect("write", "test hello", "test: 5 bytes\n");
    chip[2 * FLASH_SECTOR] ^= 1;
    assert(strstr(run("cat", "test"), "checksum mismatch"));
    // Leave one short file in place while another consumes the rest of
    // the volume. Even at the wraparound point, neither may be overwritten.
    expect("fs", "format CONFIRM", "fs: formatted\n");
    expect("write", "keep data", "keep: 4 bytes\n");
    strcpy(args, "a ");
    memset(args + 2, 'x', FLASH_SECTOR);
    args[2 + FLASH_SECTOR] = 0;
    for (unsigned i = 0; i < 509; ++i)
        assert(strstr(run("append", args), " bytes"));
    expect("df", "", "2084868 bytes, 0/510 sectors free, 2/64 files\n");
    expect("write", "keep replacement", "fs: no free sectors\n");
    expect("append", "a end", "fs: no free sectors\n");
    expect("cat", "keep", "data\n");
    expect("rm", "a", "removed\n");
    expect("append", "keep !", "keep: 5 bytes\n");
    expect("cat", "keep", "data!\n");
    puts("SwiftBSD-M NOR formatting, remount, updates, power loss, boundaries and corruption passed");
}
