// XIAO nRF52840 Sense, MSM261D3526H1CPM microphone. Each requested
// measurement is a single short burst. The clock is idle between bursts.
#include "mic.h"
#include "mabi.h"
#include <stdint.h>

enum { N = 128, RATE = 16000, BANDS = 16 };

// One quadrant of a Q14 cosine, sampled at 2*pi/128.
static int cosine(unsigned phase) {
    static const int16_t table[] = {
        16384, 16364, 16305, 16207, 16069, 15893, 15679, 15426,
        15137, 14811, 14449, 14053, 13623, 13160, 12665, 12140,
        11585, 11003, 10394, 9760, 9102, 8423, 7723, 7005,
        6270, 5520, 4756, 3981, 3196, 2404, 1606, 804,
        0,
    };
    phase %= N;
    if (phase > N/2) phase = N - phase;
    return phase <= N/4 ? table[phase] : -table[N/2 - phase];
}

// Power units here use twice the PCM amplitude, giving a 2^32 reference.
// Interpolate 10*log10(power) between powers of two without floating point.
static int dbfs(uint64_t power) {
    if (!power) return -96;
    if (power >> 32) return 0;
    unsigned shift = __builtin_clz((unsigned)power);
    unsigned fraction = ((unsigned)power << shift) >> 24;
    unsigned loss = (shift + 1) * 301 - ((fraction - 128) * 301 >> 7);
    return -(int)((loss + 50) / 100);
}

// Kept separately callable for host tests. Processing takes place on the
// console stack. No PCM buffers are exposed through the VFS or dashboard.
void mic_analyze(const int16_t *pcm, int *values) {
    int sum = 0;
    int re[N], im[N];
    uint64_t energy = 0;
    for (unsigned i = 0; i < N; ++i) sum += pcm[i];
    unsigned j = 0;
    for (unsigned i = 0; i < N; ++i) {
        int x = pcm[i] - sum / N;
        energy += (int64_t)x * x;
        // Periodic Hann window in Q15. Put samples in bit-reversed order.
        re[j] = (x * (16384 - cosine(i))) >> 15;
        im[j] = 0;
        unsigned bit = N/2;
        while (j & bit) { j ^= bit; bit >>= 1; }
        j ^= bit;
    }
    values[1] = dbfs(energy / (N / 4));

    // Radix-2 complex FFT. Wide twiddle products preserve low-level sounds.
    for (unsigned half = 1, step = N/2; half < N; half <<= 1, step >>= 1) {
        for (unsigned i = 0; i < half; ++i) {
            int c = cosine(i * step), s = cosine(i * step + N/4);
            for (unsigned a = i; a < N; a += 2 * half) {
                unsigned b = a + half;
                int r = ((int64_t)c * re[b] - (int64_t)s * im[b]) >> 14;
                int t = ((int64_t)s * re[b] + (int64_t)c * im[b]) >> 14;
                re[b] = re[a] - r;
                im[b] = im[a] - t;
                re[a] += r;
                im[a] += t;
            }
        }
    }

    uint64_t peak = 0;
    values[0] = 0;
    for (unsigned band = 0; band < BANDS; ++band) {
        uint64_t best = 0;
        for (unsigned k = band * 4; k < band * 4 + 4; ++k) {
            if (!k) continue;
            uint64_t p = (int64_t)re[k] * re[k] + (int64_t)im[k] * im[k];
            if (p > best) best = p;
            if (p > peak) {
                peak = p;
                values[0] = (int)(k * (RATE / N));
            }
        }
        // Coherent sine amplitude = 4*|X|/N after Hann windowing.
        values[2 + band] = dbfs(best >> 8);
    }
}

#ifdef XIAO
#include "platform.h"
#define REG(a) (*(volatile uint32_t *)(a))
#define PDM(off) REG(0x4001d000u + (off))
#define P0 0x50000000u
#define P1 0x50000300u
#define PIN(port,pin) REG((port) + 0x700 + 4 * (pin))

enum { POWER = 10, CLK = 0, DIN = 16, COUNT = N + 64 };
static _Alignas(4) int16_t dma[2][COUNT];
static int active;

// Nordic PDM STARTED latches PTR. Provide a second, disposable buffer
// before END, so the next DMA transfer cannot overwrite our measurement.
static int wait_event(volatile uint32_t *event, unsigned start, unsigned limit) {
    unsigned spins = 250000;
    while (!*event)
        if (milliseconds() - start >= limit || !--spins) return 0;
    return 1;
}

static void clear_dma(void) {
    for (unsigned i = 0; i < 2; ++i)
        for (unsigned j = 0; j < COUNT; ++j)
            ((volatile int16_t *)dma[i])[j] = 0;
}

int mic_active(void) { return active; }

void mic_stop(void) {
    if (!active) return;
    PDM(0x500) = 0;
    PDM(0x540) = PDM(0x544) = 0xffffffff; // disconnect CLK and DIN
    PDM(0x560) = PDM(0x564) = 0;
    REG(P1 + 0x50c) = (1u << POWER) | (1u << CLK);
    PIN(P0, DIN) = PIN(P1, CLK) = 2; // high impedance, input disconnected
    active = 0;
    clear_dma();
}

int mic_start(void) {
    if (active) return 0;
    // Seeed Sense variant: P1.10 active high, P1.00 CLK, P0.16 DIN.
    REG(P1 + 0x50c) = 1u << CLK;
    PIN(P1, CLK) = 3;
    PIN(P0, DIN) = 0;
    REG(P1 + 0x508) = 1u << POWER;
    PIN(P1, POWER) = 3 | (2u << 8); // S0H1 high drive on the supply pin
    active = 1;
    PDM(0x500) = 0;
    PDM(0x308) = ~0u;
    PDM(0x540) = 32 + CLK;
    PDM(0x544) = DIN;
    PDM(0x504) = 0x0a000000; // 1.28 MHz
    PDM(0x520) = 1;          // 80:1 decimation
    PDM(0x508) = 1;          // mono, falling edge
    PDM(0x518) = 0x28;       // 0 dB gain
    // Power-up takes up to 20 ms. A subsequent burst discards its first
    // 4 ms of microphone and filter transients before retaining any samples.
    unsigned start = milliseconds(), spins = 250000;
    while (milliseconds() - start < 17)
        if (!--spins) { mic_stop(); return -M_EIO; }
    return 0;
}

int mic_sample(int *values) {
    if (!values) return -M_EINVAL;
    if (!active) return -M_ENODEV;
    PDM(0x560) = (uintptr_t)dma[0];
    PDM(0x564) = COUNT;
    PDM(0x100) = PDM(0x104) = PDM(0x108) = 0;
    PDM(0x500) = 1;
    __asm__ volatile("dmb" ::: "memory");
    unsigned start = milliseconds();
    PDM(0x000) = 1; // START
    int ok = wait_event(&PDM(0x100), start, 5);
    if (ok) {
        PDM(0x560) = (uintptr_t)dma[1];
        ok = wait_event(&PDM(0x108), start, 17);
    }
    PDM(0x004) = 1; // STOP
    ok = wait_event(&PDM(0x104), start, 19) && ok;
    PDM(0x500) = 0;
    __asm__ volatile("dmb" ::: "memory");
    if (!ok) { mic_stop(); return -M_EIO; }
    mic_analyze(dma[0] + COUNT - N, values);
    clear_dma();
    return 0;
}
#else
int mic_active(void) { return 0; }
int mic_start(void) { return -M_ENODEV; }
void mic_stop(void) {}
int mic_sample(int *values) { (void)values; return -M_ENODEV; }
#endif
