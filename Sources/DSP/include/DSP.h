#ifndef DSS_DSP_H
#define DSS_DSP_H
#include <stdint.h>
#include <CalibrationCore.h>
#include <AudioToolbox/AudioToolbox.h>
typedef struct DSSRouter DSSRouter;
// Setup / teardown only on the control thread. Stop before destroying.
DSSRouter *dss_create(void);
// Any output ID may be 0; at least one must be nonzero to initialize capture.
// All nonzero device IDs must be distinct.
OSStatus dss_start(DSSRouter *, AudioDeviceID a, AudioDeviceID b, AudioDeviceID c);
// Reconfigure just one lane on the control thread; 0 disconnects it.
OSStatus dss_set_output(DSSRouter *, unsigned lane, AudioDeviceID device);
// Real-time safe enable/mute; preserves the lane volume and keeps capture running.
void dss_enabled(DSSRouter *, unsigned lane, int enabled);
void dss_stop(DSSRouter *);
void dss_destroy(DSSRouter *);
void dss_delay(DSSRouter *, unsigned lane, double milliseconds);
// Software amplitude controls: 0 = mute, 1 = unchanged; applied after delay.
void dss_volume(DSSRouter *, unsigned lane, double level);
void dss_master_volume(DSSRouter *, double level);
void dss_click(DSSRouter *);
float dss_input_peak(DSSRouter *);
uint64_t dss_captured_frames(DSSRouter *);
OSStatus dss_fault(DSSRouter *);
uint64_t dss_underruns(DSSRouter *, unsigned lane);
// Calibration microphone is only active during an explicit measurement session.
typedef struct DSSCalibrationRecording DSSCalibrationRecording;
OSStatus dss_calibration_begin(DSSRouter *, AudioDeviceID microphone);
OSStatus dss_calibration_trial(DSSRouter *, unsigned lane, double amplitude);
OSStatus dss_calibration_fault(DSSRouter *);
DSSCalibrationRecording *dss_calibration_end_trial(DSSRouter *);
DSSProbeMeasurement dss_calibration_analyze(const DSSCalibrationRecording *);
void dss_calibration_recording_destroy(DSSCalibrationRecording *);
void dss_calibration_end(DSSRouter *);
// Deterministic DSP test entry point; does not open any audio devices.
int dss_self_test(void);
#endif
