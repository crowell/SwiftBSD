// The shell owns the PDM peripheral. Only mic_start powers the microphone.
// mic_sample returns peak Hz, RMS dBFS and 16 peak bands in dBFS (-96..0).
// At 16 kHz each band covers 500 Hz, excluding DC and Nyquist.
#pragma once

int mic_start(void);
void mic_stop(void);
int mic_active(void);
int mic_sample(int *values);
