#include "CalibrationCore.h"
#include <stdio.h>
int main(void) {
    int code=dss_calibration_analysis_self_test();
    printf("Calibration analysis: %s (code %d)\n", code?"FAIL":"PASS",code);
    return code;
}
