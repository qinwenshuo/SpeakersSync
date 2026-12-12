#ifndef DSS_CALIBRATION_CORE_H
#define DSS_CALIBRATION_CORE_H
#include <stddef.h>
// 180 ms Hann-windowed chirp; shared by the physical output and matched filter.
double dss_probe_sample(double seconds);
typedef struct {
    int status; // 0 OK, 1 invalid input, 2 no signal/noisy, 3 clipped, 4 ambiguous timing
    double latency_ms, rms, snr_db, correlation, peak;
} DSSProbeMeasurement;
DSSProbeMeasurement dss_analyze_probe(const float *samples, size_t count, double rate, double tone_offset_seconds);
int dss_calibration_analysis_self_test(void);
#endif
