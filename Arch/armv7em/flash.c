// Seeed XIAO nRF52840 external Puya P25Q16H, or a RAM NOR model on MPS2.
#include "flash.h"

#ifdef XIAO
#include "platform.h"

// Single-lane mode 0 on the board's dedicated QSPI pins. No shared SPI
// peripheral, EasyDMA buffer constraints or nonvolatile quad-enable writes.
#define P0(offset) (*(volatile unsigned *)(0x50000000u + (offset)))
#define SET P0(0x508)
#define CLEAR P0(0x50c)
#define IN P0(0x510)
#define CONFIG(pin) P0(0x700 + 4 * (pin))
enum {
    MOSI = 20, CLK = 21, WP = 22, HOLD = 23, MISO = 24, CS = 25,
    OUTPUT = 3, INPUT_PULLUP = 3 << 2, BUSY = 1, WEL = 2
};

static int identified;
static unsigned jedec;
unsigned flash_id(void) { return jedec; }

static uint8_t transfer(uint8_t out) {
    unsigned in = 0;
    for (unsigned bit = 0x80; bit; bit >>= 1) {
        if (out & bit) SET = 1u << MOSI;
        else CLEAR = 1u << MOSI;
        SET = 1u << CLK;
        in = (in << 1) | ((IN >> MISO) & 1);
        CLEAR = 1u << CLK;
    }
    return in;
}

static void begin(uint8_t opcode) {
    CLEAR = 1u << CS;
    transfer(opcode);
}

static void address(unsigned offset) {
    transfer(offset >> 16);
    transfer(offset >> 8);
    transfer(offset);
}

static void end(void) {
    SET = 1u << CS;
    __asm__ volatile("nop\nnop\nnop"); // tSHSL >= 30 ns at 64 MHz
}

static uint8_t status(void) {
    begin(0x05);
    uint8_t sr = transfer(0xff);
    end();
    return sr;
}

// P25Q16H specifies up to 20 ms per sector, 3 ms per page. Bound the
// poll count separately so a stalled system tick cannot hang the shell.
static int ready(void) {
    unsigned start = milliseconds();
    for (unsigned i = 0; i < 50000 && milliseconds() - start < 100; ++i)
        if (!(status() & BUSY)) return 1;
    identified = 0;
    return 0;
}

int flash_init(void) {
    jedec = 0;
    SET = 1u << CS;
    CONFIG(CS) = OUTPUT;
    CLEAR = 1u << CLK;
    CONFIG(CLK) = OUTPUT;
    CONFIG(MOSI) = OUTPUT;
    CONFIG(MISO) = 0; // input, no pull
    CONFIG(WP) = CONFIG(HOLD) = INPUT_PULLUP;
    begin(0xab); // release from deep power down
    end();
    for (unsigned i = 0; i < 1024; ++i) __asm__ volatile("nop"); // tRES >= 8 us
    if (!ready()) return 0;
    begin(0x9f);
    unsigned id = 0;
    for (unsigned i = 0; i < 3; ++i) id = (id << 8) | transfer(0xff);
    end();
    jedec = id;
    identified = id == 0x856015;
    return identified;
}

static int read_bytes(unsigned offset, uint8_t *dst, unsigned len) {
    if (!identified) return 0;
    begin(0x03);
    address(offset);
    for (unsigned i = 0; i < len; ++i) dst[i] = transfer(0xff);
    end();
    return 1;
}

static int modify(unsigned offset, const uint8_t *src, unsigned len) {
    if (!identified || !ready()) return 0;
    begin(0x06); // write enable
    end();
    if ((status() & (BUSY | WEL)) != WEL) return 0;
    begin(src ? 0x02 : 0x20); // page program or sector erase
    address(offset);
    if (src)
        for (unsigned i = 0; i < len; ++i) transfer(src[i]);
    end();
    if (!ready()) return 0;
    if (status() & WEL) {
        begin(0x04); // disarm on rejected command
        end();
        return 0;
    }
    return 1;
}

#else

// MPS2-AN386 SRAM beyond the kernel's data/stack. No startup clear or
// implicit erase, so a guest reset retains the contents until QEMU exits.
static volatile uint8_t *const nor = (volatile uint8_t *)0x20100000u;

int flash_init(void) { return 1; }
unsigned flash_id(void) { return 0; }

static int read_bytes(unsigned offset, uint8_t *dst, unsigned len) {
    for (unsigned i = 0; i < len; ++i) dst[i] = nor[offset + i];
    return 1;
}

static int modify(unsigned offset, const uint8_t *src, unsigned len) {
    for (unsigned i = 0; i < len; ++i) {
        if (src) nor[offset + i] &= src[i];
        else nor[offset + i] = 0xff;
    }
    return 1;
}

#endif

int flash_read(unsigned offset, void *dst, unsigned len) {
    return dst && offset <= FLASH_BYTES && len <= FLASH_BYTES - offset &&
           read_bytes(offset, dst, len);
}

int flash_program(unsigned offset, const void *src, unsigned len) {
    return src && offset < FLASH_BYTES && len &&
           len <= FLASH_PAGE - offset % FLASH_PAGE && modify(offset, src, len);
}

int flash_erase(unsigned offset) {
    return offset < FLASH_BYTES && offset % FLASH_SECTOR == 0 &&
           modify(offset, 0, FLASH_SECTOR);
}
