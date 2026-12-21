// Host-only checks. No microphone or audio recordings are required.
#include "mic.h"
#include "mabi.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>

void mic_analyze(const int16_t *pcm, int *values);

static void bounds(int *values) {
    assert(values[0] >= 0 && values[0] < 8000 && values[0] % 125 == 0);
    for (unsigned i = 1; i < 18; ++i) assert(values[i] >= -96 && values[i] <= 0);
}

int main(void) {
    int values[18] = {0};
    int16_t pcm[128];

    assert(!mic_active() && mic_start() == -M_ENODEV);
    assert(mic_sample(values) == -M_ENODEV);
    mic_stop();
    assert(!mic_active());

    // Reject constant input, including full-scale DC offset.
    for (int dc = -32768; dc <= 32768; dc += 32768) {
        for (unsigned i = 0; i < 128; ++i) pcm[i] = dc == 32768 ? 32767 : dc;
        mic_analyze(pcm, values);
        assert(values[0] == 0);
        for (unsigned i = 1; i < 18; ++i) assert(values[i] == -96);
    }

    // 1000 Hz sine, half-scale peak plus a DC bias. RMS is -9.03 dBFS,
    // peak is -6.02 dBFS. Hann sidelobes at adjacent bins are -12 dBFS.
    static const int16_t tone[] = {
        0, 6269, 11585, 15137, 16384, 15137, 11585, 6269,
        0, -6269, -11585, -15137, -16384, -15137, -11585, -6269
    };
    for (unsigned i = 0; i < 128; ++i) pcm[i] = tone[i % 16] + 777;
    mic_analyze(pcm, values);
    assert(values[0] == 1000 && values[1] == -9);
    assert(values[4] == -6 && values[3] == -12);
    assert(values[2] < -75 && values[5] < -75);

    // Triangle waves exercise all 16 bands without libm.
    for (unsigned k = 1; k < 64; ++k) {
        for (unsigned i = 0; i < 128; ++i) {
            int phase = (i * k) & 127;
            pcm[i] = ((phase > 64 ? 128 - phase : phase) - 32) * 900;
        }
        mic_analyze(pcm, values);
        bounds(values);
        assert(values[0] == (int)k * 125);
        // k=32 yields a four-sample sinusoid of amplitude 28800.
        assert(values[2 + k / 4] == (k == 32 ? -1 : -3));
    }

    for (unsigned i = 0; i < 128; ++i) pcm[i] = i % 2 ? 32767 : -32768;
    mic_analyze(pcm, values);
    bounds(values);
    assert(values[1] == 0);
    for (unsigned i = 0; i < 128; ++i) pcm[i] = i == 64 ? 32767 : -32768;
    mic_analyze(pcm, values);
    bounds(values);
    puts("SwiftBSD-M PDM unavailable path, DC rejection, RMS and 16-band FFT passed");
    return 0;
}
