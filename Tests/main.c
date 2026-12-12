#include "DSP.h"
#include <stdio.h>
int main(void) {
    int result = dss_self_test();
    printf("DSP self-test: %s (code %d)\n", result ? "FAIL" : "PASS", result);
    return result;
}
